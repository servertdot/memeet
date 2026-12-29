import SwiftUI
import MeMeetCore

struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var contentAreaWidth: CGFloat = 888
    @State private var dismissedSearchQuery: String?
    @State private var isFTSSearchExpanded: Bool = true

    private var hasListColumn: Bool {
        appState.selectedSection == .dictations || appState.selectedSection == .meetings
    }

    private var toolbarSearchWidth: CGFloat {
        let preferred: CGFloat = 300
        guard hasListColumn else { return preferred }
        let minimumGapFromList: CGFloat = 14
        let maxWithoutOverlap = contentAreaWidth - 2 * (MeMeetTheme.listColumnWidth + minimumGapFromList)
        return max(150, min(preferred, floor(maxWithoutOverlap)))
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $appState.columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 214, ideal: 232, max: 260)
                .background(MeMeetTheme.sidebarBg.ignoresSafeArea())
        } detail: {
            VStack(spacing: 0) {
                if shouldShowFTSSearchBar {
                    ftsSearchResultsBar
                }

                contentArea
            }
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { contentAreaWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, newWidth in
                            if abs(contentAreaWidth - newWidth) >= 1 {
                                contentAreaWidth = newWidth
                            }
                        }
                }
            )
            .background(MeMeetTheme.detailBg.ignoresSafeArea())
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItem(placement: .principal) {
                InstantTextField(
                    placeholder: appState.tr("Search meetings, dictations, terms…", ru: "Поиск созвонов, диктовок, терминов…"),
                    text: $appState.searchQuery,
                    iconName: "magnifyingglass",
                    iconSize: 12,
                    fontSize: 12.5,
                    horizontalPadding: 10,
                    height: 34,
                    showClearButton: true
                )
                .frame(width: toolbarSearchWidth, height: 34)
            }
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background(MeMeetTheme.detailBg)
        .background(WindowTitlebarConfigurator())
        .onChange(of: appState.searchQuery) { _, newValue in
            if dismissedSearchQuery != newValue {
                dismissedSearchQuery = nil
            }
        }
        .sheet(isPresented: $appState.showOnboardingWindow) {
            OnboardingView(appState: appState, onFinish: {
                appState.showOnboardingWindow = false
            })
        }
        .sheet(isPresented: Bindable(appState.modelAndUpdateStore).showUpdateSheet) {
            if let release = appState.modelAndUpdateStore.availableRelease {
                UpdateAvailableSheet(appState: appState, release: release) {
                    appState.modelAndUpdateStore.showUpdateSheet = false
                }
            }
        }
    }

    // MARK: - Left Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Primary Record button + Import Audio button (matching reference layout)
            HStack(spacing: 8) {
                Button {
                    if appState.selectedSection == .dictations && !appState.isMeetingRecording {
                        appState.toggleDictation()
                    } else {
                        appState.toggleMeetingRecording()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: isPrimaryRecording ? "stop.circle.fill" : "record.circle")
                            .font(.system(size: 14, weight: .semibold))
                        Text(recordButtonTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        Capsule()
                            .fill(isPrimaryRecording ? MeMeetTheme.recordRed : MeMeetTheme.recordGreen)
                    )
                }
                .buttonStyle(.plain)
                .disabled(appState.dictationPhase == .finalizing)

                Button {
                    appState.importAndTranscribeAudioFile()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.06))
                            .overlay(Circle().stroke(MeMeetTheme.border, lineWidth: 1))
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textPrimary)
                    }
                    .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .help(appState.tr("Import audio file (.wav / .m4a / .mp3)", ru: "Импортировать аудиофайл (.wav / .m4a / .mp3)"))
            }
            .padding(.top, 6)

            // Main Navigation
            VStack(spacing: 3) {
                ForEach(SidebarSection.allCases) { section in
                    sidebarItem(section)
                }

                // Opens standalone floating Settings window
                Button {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 13))
                            .foregroundStyle(MeMeetTheme.textSecondary)
                            .frame(width: 18)
                        Text(appState.tr("Settings", ru: "Настройки"))
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.85))
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)

            Spacer()

            if let release = appState.modelAndUpdateStore.availableRelease {
                Button {
                    appState.modelAndUpdateStore.showUpdateSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(appState.tr(
                            "Update \(release.tagName) available",
                            ru: "Обновление \(release.tagName)"
                        ))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }
                    .foregroundStyle(MeMeetTheme.recordGreen)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6.5)
                    .background(
                        Capsule()
                            .fill(MeMeetTheme.recordGreen.opacity(0.13))
                            .overlay(
                                Capsule().stroke(MeMeetTheme.recordGreen.opacity(0.32), lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .help(appState.tr("View release notes & download", ru: "Посмотреть изменения и скачать"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MeMeetTheme.sidebarBg)
    }

    private var isPrimaryRecording: Bool {
        appState.isMeetingRecording || appState.dictationPhase == .recording
    }

    private var recordButtonTitle: String {
        if appState.isMeetingRecording { return appState.tr("Stop Meeting", ru: "Стоп созвон") }
        switch appState.dictationPhase {
        case .idle:
            return appState.selectedSection == .dictations
                ? appState.tr("Record", ru: "Запись")
                : appState.tr("Record Call", ru: "Записать созвон")
        case .recording:
            return appState.tr("Stop", ru: "Стоп")
        case .finalizing:
            return appState.tr("Finishing…", ru: "Завершение…")
        }
    }

    private func sidebarItem(_ section: SidebarSection) -> some View {
        let isSelected = appState.selectedSection == section
        return Button {
            appState.selectedSection = section
        } label: {
            HStack(spacing: 10) {
                Image(systemName: section.icon)
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? .white : MeMeetTheme.textSecondary)
                    .frame(width: 18)

                Text(section.title(for: appState.appLanguage))
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .white : MeMeetTheme.textPrimary.opacity(0.85))

                if section == .meetings && appState.isMeetingRecording {
                    Circle()
                        .fill(MeMeetTheme.recordRed)
                        .frame(width: 7, height: 7)
                }

                Spacer()

                if let count = badgeCount(for: section), count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isSelected ? .white.opacity(0.85) : MeMeetTheme.textMuted)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? MeMeetTheme.selectedRowBg : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func badgeCount(for section: SidebarSection) -> Int? {
        switch section {
        case .dictations: return appState.dictations.count
        case .meetings: return appState.meetings.count
        case .people: return appState.speakerProfiles.count
        case .dictionary: return appState.unifiedDictionaryEntries.count
        }
    }

    // MARK: - FTS5 Instant Search Results Bar

    private var shouldShowFTSSearchBar: Bool {
        let trimmed = appState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !appState.ftsSearchHits.isEmpty else { return false }
        return dismissedSearchQuery != appState.searchQuery
    }

    private var ftsSearchResultsBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle.magnifyingglass")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.accentBlue)

                Text(appState.tr(
                    "Instant Search · \(appState.ftsSearchHits.count) matches",
                    ru: "Мгновенный поиск · \(appState.ftsSearchHits.count) совп."
                ))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.9))

                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        isFTSSearchExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isFTSSearchExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.05)))
                }
                .buttonStyle(.plain)
                .help(isFTSSearchExpanded
                    ? appState.tr("Collapse results", ru: "Свернуть результаты")
                    : appState.tr("Expand results", ru: "Развернуть результаты")
                )

                Button {
                    appState.searchQuery = ""
                    dismissedSearchQuery = nil
                } label: {
                    Text(appState.tr("Clear", ru: "Очистить"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)

                Button {
                    dismissedSearchQuery = appState.searchQuery
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.05)))
                }
                .buttonStyle(.plain)
                .help(appState.tr("Hide quick results", ru: "Скрыть панель результатов"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            if isFTSSearchExpanded {
                Divider().overlay(MeMeetTheme.border)

                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(appState.ftsSearchHits.prefix(12)) { hit in
                            Button {
                                appState.openSearchHit(hit)
                                dismissedSearchQuery = appState.searchQuery
                            } label: {
                                HStack(alignment: .center, spacing: 9) {
                                    ftsKindBadge(hit.kind)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hit.title)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(MeMeetTheme.textPrimary)
                                            .lineLimit(1)

                                        highlightedSnippetText(hit.snippet, query: appState.searchQuery)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(MeMeetTheme.textSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }

                                    Spacer(minLength: 6)

                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(MeMeetTheme.textMuted)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.white.opacity(0.03))
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 168)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MeMeetTheme.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(MeMeetTheme.strongBorder, lineWidth: 1)
                )
        )
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private func ftsKindBadge(_ kind: FTSSearchHit.Kind) -> some View {
        let (label, color): (String, Color) = {
            switch kind {
            case .meeting:
                return (appState.tr("Meeting", ru: "Созвон"), MeMeetTheme.accentBlue)
            case .segment:
                return (appState.tr("Transcript", ru: "Транскрипт"), MeMeetTheme.recordGreen)
            case .dictation:
                return (appState.tr("Dictation", ru: "Диктовка"), MeMeetTheme.warningAmber)
            }
        }()
        return Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                Capsule().fill(color.opacity(0.15))
            )
            .fixedSize()
    }

    private func highlightedSnippetText(_ snippet: String, query: String) -> Text {
        // SQLite FTS5 wraps matched tokens in «...»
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
                    highlighted.backgroundColor = MeMeetTheme.accentBlue.opacity(0.28)
                    attr.append(highlighted)
                }
                remaining = remaining[remaining.index(after: closeIdx)...]
            }
            if !remaining.isEmpty {
                attr.append(AttributedString(String(remaining)))
            }
            return Text(attr)
        }

        // Fallback highlight for preview-mode or LIKE search snippets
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
                attr[found].backgroundColor = MeMeetTheme.accentBlue.opacity(0.28)
                searchRange = found.upperBound..<attr.endIndex
            }
        }
        return Text(attr)
    }

    // MARK: - Main Content Area

    @ViewBuilder
    private var contentArea: some View {
        switch appState.selectedSection {
        case .dictations:
            HStack(spacing: 0) {
                DictationListView(appState: appState)
                    .frame(width: MeMeetTheme.listColumnWidth)
                    .background(MeMeetTheme.listBg)

                Rectangle()
                    .fill(MeMeetTheme.border)
                    .frame(width: 1)

                DictationDetailView(appState: appState)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MeMeetTheme.detailBg)
            }
        case .meetings:
            MeetingsWorkspaceView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
        case .people:
            PeopleView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
        case .dictionary:
            DictionaryView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
        }
    }
}
