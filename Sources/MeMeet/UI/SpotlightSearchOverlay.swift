import SwiftUI
import AppKit
import MeMeetCore

/// Spotlight / Raycast-style floating search palette over the main window.
/// Supports instant SQLite FTS5 search across meetings, transcript segments, dictations,
/// plus Dictionary entries, People profiles, recent items, and Ask All Meetings AI jump.
struct SpotlightSearchOverlay: View {
    @ObservedObject var appState: AppState
    @FocusState private var isInputFocused: Bool
    @State private var selectedIndex: Int = 0

    private enum SearchItem: Identifiable {
        case ftsHit(FTSSearchHit)
        case recentMeeting(MeetingRecord)
        case recentDictation(DictationRecord)
        case dictionaryEntry(AppState.UnifiedDictionaryEntry)
        case speakerProfile(SpeakerProfile)
        case askAllMeetings(query: String)

        var id: String {
            switch self {
            case .ftsHit(let hit): return "fts_\(hit.id)"
            case .recentMeeting(let m): return "recent_meeting_\(m.id)"
            case .recentDictation(let d): return "recent_dict_\(d.id)"
            case .dictionaryEntry(let e): return "dict_entry_\(e.id)"
            case .speakerProfile(let p): return "person_\(p.id)"
            case .askAllMeetings(let q): return "ask_all_\(q)"
            }
        }
    }

    private var trimmedQuery: String {
        appState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var displayedItems: [SearchItem] {
        var items: [SearchItem] = []

        if trimmedQuery.isEmpty {
            items.append(.askAllMeetings(query: ""))
            for meeting in appState.meetings.prefix(4) {
                items.append(.recentMeeting(meeting))
            }
            for dictation in appState.dictations.prefix(3) {
                items.append(.recentDictation(dictation))
            }
            return items
        }

        let lower = trimmedQuery.lowercased()

        // 1. SQLite FTS5 hits (meetings, transcript segments, dictations)
        for hit in appState.ftsSearchHits.prefix(18) {
            items.append(.ftsHit(hit))
        }

        // 2. Matching Dictionary entries
        let dictMatches = appState.unifiedDictionaryEntries.filter { entry in
            entry.phrase.lowercased().contains(lower)
                || entry.corrections.contains(where: { $0.wrongText.lowercased().contains(lower) })
        }
        for entry in dictMatches.prefix(4) {
            items.append(.dictionaryEntry(entry))
        }

        // 3. Matching People profiles
        let peopleMatches = appState.speakerProfiles.filter {
            $0.name.lowercased().contains(lower) || $0.notes.lowercased().contains(lower)
        }
        for person in peopleMatches.prefix(3) {
            items.append(.speakerProfile(person))
        }

        // 4. Always offer Ask All Meetings AI jump at the bottom
        items.append(.askAllMeetings(query: trimmedQuery))
        return items
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Subtle dimmed click-outside scrim
            Color.black.opacity(0.46)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    dismiss()
                }

            // Floating Spotlight Card
            VStack(spacing: 0) {
                searchInputHeader

                Divider().overlay(MeMeetTheme.strongBorder)

                resultsList

                Divider().overlay(MeMeetTheme.border)

                footerBar
            }
            .frame(width: 610)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(hex: 0x1B1C20))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.62), radius: 38, x: 0, y: 18)
            .padding(.top, 56)
            .padding(.horizontal, 24)
        }
        .onAppear {
            selectedIndex = 0
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
        .onChange(of: appState.searchQuery) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onKeyPress(.downArrow) {
            let count = displayedItems.count
            if count > 0 {
                selectedIndex = (selectedIndex + 1) % count
            }
            return .handled
        }
        .onKeyPress(.upArrow) {
            let count = displayedItems.count
            if count > 0 {
                selectedIndex = (selectedIndex - 1 + count) % count
            }
            return .handled
        }
        .onKeyPress(.return) {
            activateSelected()
            return .handled
        }
    }

    // MARK: - Search Input Header

    private var searchInputHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(MeMeetTheme.accentBlue)

            TextField(
                "",
                text: $appState.searchQuery,
                prompt: Text(appState.tr(
                    "Search meetings, transcripts, dictations, terms…",
                    ru: "Поиск по созвонам, транскриптам, диктовкам, терминам…"
                ))
                .foregroundStyle(MeMeetTheme.textMuted)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 16, weight: .regular))
            .foregroundStyle(MeMeetTheme.textPrimary)
            .focused($isInputFocused)
            .onSubmit {
                activateSelected()
            }
            .onExitCommand {
                dismiss()
            }

            if !appState.searchQuery.isEmpty {
                Button {
                    appState.searchQuery = ""
                    isInputFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(MeMeetTheme.textMuted)
                }
                .buttonStyle(.plain)
                .help(appState.tr("Clear search", ru: "Очистить поиск"))
            }

            Text("ESC")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(MeMeetTheme.textMuted)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(MeMeetTheme.border, lineWidth: 1)
                        )
                )
                .onTapGesture {
                    dismiss()
                }
        }
        .padding(.horizontal, 18)
        .frame(height: 54)
    }

    // MARK: - Results List

    private var resultsList: some View {
        let items = displayedItems
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if trimmedQuery.isEmpty {
                        sectionHeader(appState.tr("Quick Jump & Recent", ru: "Быстрый переход и недавнее"))
                    } else if appState.ftsSearchHits.isEmpty && items.count == 1 {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 12))
                                .foregroundStyle(MeMeetTheme.textMuted)
                            Text(appState.tr(
                                "No exact matches for \"\(trimmedQuery)\"",
                                ru: "Точных совпадений для «\(trimmedQuery)» не найдено"
                            ))
                            .font(.system(size: 12.5))
                            .foregroundStyle(MeMeetTheme.textSecondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    } else {
                        sectionHeader(appState.tr(
                            "Results · \(max(0, items.count - 1)) matches",
                            ru: "Результаты · \(max(0, items.count - 1)) совп."
                        ))
                    }

                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let isSelected = index == clampedSelectedIndex(for: items.count)
                        Button {
                            activate(item)
                        } label: {
                            rowView(for: item, isSelected: isSelected)
                        }
                        .buttonStyle(.plain)
                        .id(item.id)
                        .onHover { hovering in
                            if hovering {
                                selectedIndex = index
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .frame(maxHeight: 370)
            .onChange(of: selectedIndex) { _, newIdx in
                guard newIdx >= 0, newIdx < items.count else { return }
                withAnimation(.easeOut(duration: 0.1)) {
                    proxy.scrollTo(items[newIdx].id, anchor: .center)
                }
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(MeMeetTheme.textMuted)
            .padding(.horizontal, 10)
            .padding(.top, 2)
            .padding(.bottom, 4)
    }

    @ViewBuilder
    private func rowView(for item: SearchItem, isSelected: Bool) -> some View {
        HStack(alignment: .center, spacing: 11) {
            badgeView(for: item)

            VStack(alignment: .leading, spacing: 2.5) {
                titleView(for: item)
                subtitleView(for: item)
            }

            Spacer(minLength: 8)

            if isSelected {
                Text("↵")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(MeMeetTheme.accentBlue.opacity(0.55))
                    )
            } else {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textMuted.opacity(0.75))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? MeMeetTheme.accentBlue.opacity(0.20) : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(isSelected ? MeMeetTheme.accentBlue.opacity(0.42) : Color.clear, lineWidth: 1)
                )
        )
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func badgeView(for item: SearchItem) -> some View {
        switch item {
        case .ftsHit(let hit):
            kindBadge(for: hit.kind)
        case .recentMeeting:
            pillBadge(appState.tr("Meeting", ru: "Созвон"), color: MeMeetTheme.accentBlue)
        case .recentDictation:
            pillBadge(appState.tr("Dictation", ru: "Диктовка"), color: MeMeetTheme.warningAmber)
        case .dictionaryEntry:
            pillBadge(appState.tr("Dictionary", ru: "Словарь"), color: Color(hex: 0xA855F7))
        case .speakerProfile:
            pillBadge(appState.tr("Person", ru: "Человек"), color: Color(hex: 0x2DD4BF))
        case .askAllMeetings:
            pillBadge(appState.tr("Ask AI", ru: "AI-чат"), color: MeMeetTheme.accentBlue, icon: "sparkles")
        }
    }

    private func kindBadge(for kind: FTSSearchHit.Kind) -> some View {
        switch kind {
        case .meeting:
            return pillBadge(appState.tr("Meeting", ru: "Созвон"), color: MeMeetTheme.accentBlue)
        case .segment:
            return pillBadge(appState.tr("Transcript", ru: "Транскрипт"), color: MeMeetTheme.recordGreen)
        case .dictation:
            return pillBadge(appState.tr("Dictation", ru: "Диктовка"), color: MeMeetTheme.warningAmber)
        }
    }

    private func pillBadge(_ label: String, color: Color, icon: String? = nil) -> some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
            }
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(minWidth: 74)
        .background(
            Capsule().fill(color.opacity(0.16))
        )
        .fixedSize()
    }

    @ViewBuilder
    private func titleView(for item: SearchItem) -> some View {
        switch item {
        case .ftsHit(let hit):
            Text(hit.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary)
                .lineLimit(1)
        case .recentMeeting(let m):
            Text(m.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary)
                .lineLimit(1)
        case .recentDictation(let d):
            Text(d.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary)
                .lineLimit(1)
        case .dictionaryEntry(let e):
            Text(e.phrase)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary)
                .lineLimit(1)
        case .speakerProfile(let p):
            Text(p.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary)
                .lineLimit(1)
        case .askAllMeetings(let q):
            Text(
                q.isEmpty
                    ? appState.tr("Ask All Meetings with AI…", ru: "Спросить по всем созвонам через AI…")
                    : appState.tr("Ask All Meetings about \"\(q)\"", ru: "Спросить по всем созвонам: «\(q)»")
            )
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(MeMeetTheme.textPrimary)
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private func subtitleView(for item: SearchItem) -> some View {
        switch item {
        case .ftsHit(let hit):
            highlightedSnippetText(hit.snippet, query: trimmedQuery)
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .lineLimit(2)
                .truncationMode(.tail)
        case .recentMeeting(let m):
            Text(m.previewText.isEmpty ? appState.tr("\(m.segmentCount) turns", ru: "\(m.segmentCount) реплик") : m.previewText)
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        case .recentDictation(let d):
            Text(d.displayText)
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        case .dictionaryEntry(let e):
            let aliasText = e.corrections.map(\.wrongText).joined(separator: ", ")
            Text(aliasText.isEmpty ? appState.tr("Boosted dictionary term", ru: "Термин в словаре") : "← \(aliasText)")
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .lineLimit(1)
        case .speakerProfile(let p):
            Text(p.notes.isEmpty ? appState.tr("Saved voice profile (\(p.sampleCount) samples)", ru: "Голосовой профиль (\(p.sampleCount) сэмплов)") : p.notes)
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .lineLimit(1)
        case .askAllMeetings:
            Text(appState.tr(
                "Cross-meeting RAG + SQLite FTS5 answer with source citations",
                ru: "Ответ по всей базе созвонов с кликабельными ссылками на встречи"
            ))
            .font(.system(size: 12))
            .foregroundStyle(MeMeetTheme.textSecondary)
            .lineLimit(1)
        }
    }

    // MARK: - Footer Hints

    private var footerBar: some View {
        HStack(spacing: 14) {
            hintItem("↑↓", label: appState.tr("Navigate", ru: "Выбор"))
            hintItem("↵", label: appState.tr("Open", ru: "Открыть"))
            hintItem("Esc", label: appState.tr("Close", ru: "Закрыть"))

            Spacer()

            Text("SQLite FTS5")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MeMeetTheme.textMuted)
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
        .background(Color.white.opacity(0.02))
    }

    private func hintItem(_ key: String, label: String) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                )
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(MeMeetTheme.textMuted)
        }
    }

    // MARK: - Actions & Highlighting

    private func clampedSelectedIndex(for count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, selectedIndex), count - 1)
    }

    private func activateSelected() {
        let items = displayedItems
        guard !items.isEmpty else { return }
        let idx = clampedSelectedIndex(for: items.count)
        activate(items[idx])
    }

    private func activate(_ item: SearchItem) {
        switch item {
        case .ftsHit(let hit):
            appState.openSearchHit(hit)
        case .recentMeeting(let m):
            appState.isSearchPopupPresented = false
            appState.showGlobalMeetingsChat = false
            appState.selectedSection = .meetings
            appState.selectMeeting(id: m.id)
        case .recentDictation(let d):
            appState.isSearchPopupPresented = false
            appState.selectedSection = .dictations
            appState.selectedDictationId = d.id
        case .dictionaryEntry:
            appState.isSearchPopupPresented = false
            appState.selectedSection = .dictionary
        case .speakerProfile:
            appState.isSearchPopupPresented = false
            appState.selectedSection = .people
        case .askAllMeetings(let q):
            appState.isSearchPopupPresented = false
            appState.selectedSection = .meetings
            appState.showGlobalMeetingsChat = true
            if !q.isEmpty {
                appState.searchQuery = ""
                appState.sendGlobalMeetingsQuestion(q)
            }
        }
    }

    private func dismiss() {
        appState.closeSearchPopup(clearQuery: false)
    }

    private func highlightedSnippetText(_ snippet: String, query: String) -> Text {
        if snippet.contains("«") && snippet.contains("»") {
            var attr = AttributedString()
            var remaining = snippet[...]
            while let openIdx = remaining.firstIndex(of: "«"),
                  let closeIdx = remaining[remaining.index(after: openIdx)...].firstIndex(of: "»") {
                let prefix = String(remaining[..<openIdx])
                if !prefix.isEmpty {
                    attr.append(AttributedString(prefix))
                }
                let matchStart = remaining.index(after: openIdx)
                let matchText = String(remaining[matchStart..<closeIdx])
                if !matchText.isEmpty {
                    var highlighted = AttributedString(matchText)
                    highlighted.foregroundColor = .white
                    highlighted.inlinePresentationIntent = .stronglyEmphasized
                    highlighted.backgroundColor = MeMeetTheme.accentBlue.opacity(0.32)
                    attr.append(highlighted)
                }
                remaining = remaining[remaining.index(after: closeIdx)...]
            }
            if !remaining.isEmpty {
                attr.append(AttributedString(String(remaining)))
            }
            return Text(attr)
        }

        var attr = AttributedString(snippet)
        let tokens = query
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { $0.count >= 2 }
        for token in tokens {
            var searchRange = attr.startIndex..<attr.endIndex
            while let found = attr[searchRange].range(of: token, options: .caseInsensitive) {
                attr[found].foregroundColor = .white
                attr[found].inlinePresentationIntent = .stronglyEmphasized
                attr[found].backgroundColor = MeMeetTheme.accentBlue.opacity(0.32)
                searchRange = found.upperBound..<attr.endIndex
            }
        }
        return Text(attr)
    }
}
