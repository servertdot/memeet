import SwiftUI
import MeMeetCore

struct MainWindowView: View {
    @ObservedObject var appState: AppState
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
                    TextField("Search dictations, terms, apps…", text: $appState.searchQuery)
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
                .padding(.horizontal, 12)
                .frame(width: 340, height: 30)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.055))
                        .overlay(Capsule().stroke(MeMeetTheme.strongBorder, lineWidth: 1))
                )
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
                    if appState.selectedSection == .meetings || appState.isMeetingRecording {
                        appState.toggleMeetingRecording()
                    } else {
                        appState.toggleDictation()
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
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .frame(width: 36, height: 36)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(0.06))
                                .overlay(Circle().stroke(MeMeetTheme.border, lineWidth: 1))
                        )
                }
                .buttonStyle(.plain)
                .help("Импортировать аудиофайл (.wav / .m4a / .mp3)")
            }
            .padding(.top, 6)

            // Compact dual-hotkey pill (clickable -> Settings)
            Button {
                appState.selectedSection = .settings
            } label: {
                VStack(spacing: 4) {
                    hotkeySummaryRow(label: "Hold", key: appState.pushToTalkHotkey?.displayString ?? "—")
                    hotkeySummaryRow(label: "Toggle", key: appState.toggleHotkey?.displayString ?? "—")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.04))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(MeMeetTheme.border, lineWidth: 1)
                        )
                )
            }
            .buttonStyle(.plain)
            .help("Настроить горячие клавиши")

            // Main Navigation
            VStack(spacing: 3) {
                ForEach(SidebarSection.allCases) { section in
                    sidebarItem(section)
                }
            }
            .padding(.top, 6)

            Spacer()

            // Bottom Engine Status Card
            engineStatusCard
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MeMeetTheme.sidebarBg)
    }

    private func hotkeySummaryRow(label: String, key: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(MeMeetTheme.textMuted)
            Spacer()
            Text(key)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(MeMeetTheme.textSecondary)
        }
    }

    private var isPrimaryRecording: Bool {
        appState.isMeetingRecording || appState.dictationPhase == .recording
    }

    private var recordButtonTitle: String {
        if appState.isMeetingRecording { return "Stop Meeting" }
        switch appState.dictationPhase {
        case .idle:
            return appState.selectedSection == .meetings ? "Record Call" : "Record"
        case .recording:
            return "Stop"
        case .finalizing:
            return "Finishing…"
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

                Text(section.title)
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
        default: return nil
        }
    }

    private var engineStatusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(statusTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .lineLimit(1)
            }
            Text(statusSubtitle)
                .font(.system(size: 10.5))
                .foregroundStyle(MeMeetTheme.textMuted)
                .lineLimit(2)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(MeMeetTheme.border, lineWidth: 1)
                )
        )
    }

    private var statusDotColor: Color {
        switch appState.engineStatus {
        case .ready: return MeMeetTheme.recordGreen
        case .loading: return MeMeetTheme.warningAmber
        case .missingModels, .error: return MeMeetTheme.recordRed
        }
    }

    private var statusTitle: String {
        switch appState.engineStatus {
        case .loading: return "Loading tinyasr…"
        case .ready(let model, _, _): return "tinyasr · \(model.replacingOccurrences(of: ".tzf", with: ""))"
        case .missingModels: return "Models missing"
        case .error: return "Engine error"
        }
    }

    private var statusSubtitle: String {
        switch appState.engineStatus {
        case .loading: return "Initializing INT4 engine"
        case .ready(_, let threads, _):
            let diar = appState.isDiarizationReady ? " · ANE Diarization" : ""
            return "Offline · \(threads)P · \(appState.languageMode.shortLabel)\(diar)"
        case .missingModels(let msg): return msg
        case .error(let msg): return msg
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
        case .settings:
            SettingsView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
        }
    }
}
