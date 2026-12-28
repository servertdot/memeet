import SwiftUI
import MeMeetCore

struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 214, ideal: 232, max: 260)
                .background(MeMeetTheme.sidebarBg.ignoresSafeArea())
        } detail: {
            contentArea
                .background(MeMeetTheme.detailBg.ignoresSafeArea())
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    TextField(appState.tr("Search meetings, dictations, terms…", ru: "Поиск созвонов, диктовок, терминов…"), text: $appState.searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                    if !appState.searchQuery.isEmpty {
                        Button {
                            appState.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(MeMeetTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: 320, height: 28)
            }
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background(MeMeetTheme.detailBg)
        .background(WindowTitlebarConfigurator())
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
        case .dictionary: return appState.dictionaryTerms.count
        case .corrections: return appState.correctionPairs.count
        }
    }

    // MARK: - Main Content Area

    @ViewBuilder
    private var contentArea: some View {
        switch appState.selectedSection {
        case .dictations:
            HStack(spacing: 0) {
                DictationListView(appState: appState)
                    .frame(width: 290)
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
        case .corrections:
            CorrectionsView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
        }
    }
}
