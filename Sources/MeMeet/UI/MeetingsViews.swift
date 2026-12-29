import SwiftUI
import AppKit
import MeMeetCore

// MARK: - Meetings 2-Pane Workspace (Middle List + Right Detail)

struct MeetingsWorkspaceView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        HStack(spacing: 0) {
            MeetingListView(appState: appState)
                .frame(width: MeMeetTheme.listColumnWidth)
                .background(MeMeetTheme.listBg)

            Rectangle()
                .fill(MeMeetTheme.border)
                .frame(width: 1)

            if appState.showGlobalMeetingsChat {
                GlobalMeetingsChatView(
                    appState: appState,
                    onClose: { appState.showGlobalMeetingsChat = false }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
            } else {
                MeetingDetailView(appState: appState)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MeMeetTheme.detailBg)
            }
        }
    }
}

// MARK: - Middle Column: Meetings List

struct MeetingListView: View {
    @ObservedObject var appState: AppState

    private var groupedMeetings: [(label: String, items: [MeetingRecord])] {
        let cal = Calendar.current
        let df = DateFormatter()
        df.locale = appState.appLanguage.locale
        df.dateFormat = appState.appLanguage == .russian ? "d MMM yyyy" : "MMM d, yyyy"

        var groups: [(String, [MeetingRecord])] = []
        var indexByKey: [String: Int] = [:]

        for item in appState.filteredMeetings {
            let label: String
            if cal.isDateInToday(item.startedAt) {
                label = appState.tr("TODAY", ru: "СЕГОДНЯ")
            } else if cal.isDateInYesterday(item.startedAt) {
                label = appState.tr("YESTERDAY", ru: "ВЧЕРА")
            } else {
                label = df.string(from: item.startedAt).uppercased(with: appState.appLanguage.locale)
            }
            if let idx = indexByKey[label] {
                groups[idx].1.append(item)
            } else {
                indexByKey[label] = groups.count
                groups.append((label, [item]))
            }
        }
        return groups
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(appState.tr("All Meetings", ru: "Все созвоны"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Spacer()
                Text("\(appState.filteredMeetings.count)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            // Prominent "Ask All Meetings" global cross-meeting AI chat entry
            Button {
                appState.showGlobalMeetingsChat = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(appState.showGlobalMeetingsChat ? .white : MeMeetTheme.accentBlue)
                    Text(appState.tr("Ask All Meetings", ru: "Спросить по всем созвонам"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(appState.showGlobalMeetingsChat ? .white : MeMeetTheme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(appState.showGlobalMeetingsChat ? Color.white.opacity(0.85) : MeMeetTheme.textSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7.5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            appState.showGlobalMeetingsChat
                                ? LinearGradient(
                                    colors: [MeMeetTheme.accentBlue, MeMeetTheme.accentBlue.opacity(0.82)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                : LinearGradient(
                                    colors: [MeMeetTheme.accentBlue.opacity(0.15), Color(hex: 0xA855F7).opacity(0.12)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(
                                    appState.showGlobalMeetingsChat
                                        ? MeMeetTheme.accentBlue.opacity(0.85)
                                        : MeMeetTheme.accentBlue.opacity(0.32),
                                    lineWidth: 1
                                )
                        )
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .help(appState.tr("Ask AI across all recorded meetings", ru: "Задать вопрос AI по всем записанным созвонам"))

            // Pre-meeting context input (fed into both tinyasr channels on Start)
            if !appState.isMeetingRecording {
                InstantTextField(
                    placeholder: appState.tr("Participants / topic…", ru: "Участники / тема…"),
                    text: $appState.preMeetingContextHint,
                    iconName: "person.2",
                    iconSize: 11,
                    fontSize: 11.5,
                    horizontalPadding: 9,
                    height: 26,
                    showClearButton: true,
                    helpText: appState.tr("Participants / topic (boosted in dictionary)", ru: "Участники / тема (подсказка для словаря)")
                )
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color.white.opacity(0.04))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border))
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }

            Divider().overlay(MeMeetTheme.border)

            if appState.filteredMeetings.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "person.2.wave.2")
                        .font(.system(size: 28))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(appState.tr("No meetings yet", ru: "Созвонов пока нет"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text(appState.tr(
                        "Click Record Call to capture\nyour mic + system audio.",
                        ru: "Нажмите «Записать созвон»,\nчтобы записать «Я» + системный звук."
                    ))
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(groupedMeetings, id: \.label) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.label)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(MeMeetTheme.textMuted)
                                    .padding(.horizontal, 10)

                                ForEach(group.items) { meeting in
                                    meetingRow(meeting)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private func meetingRow(_ meeting: MeetingRecord) -> some View {
        let isSelected = !appState.showGlobalMeetingsChat && appState.selectedMeeting?.id == meeting.id
        let isLive = appState.isMeetingRecording && appState.activeRecordingMeetingId == meeting.id

        return Button {
            appState.showGlobalMeetingsChat = false
            appState.selectMeeting(id: meeting.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(meeting.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    if isLive {
                        Text("LIVE")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(MeMeetTheme.recordRed))
                    } else if !meeting.summaryMarkdown.isEmpty {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MeMeetTheme.accentBlue)
                    }
                }

                HStack(spacing: 5) {
                    Text(formatMeetingTime(meeting.startedAt))
                    Text("·")
                    Text(isLive
                        ? LLMService.formatTimestamp(Double(appState.meetingElapsedSeconds))
                        : formatMeetingDuration(meeting.durationMs, language: appState.appLanguage))
                    if meeting.segmentCount > 0 {
                        Text("·")
                        Text(appState.tr("\(meeting.segmentCount) turns", ru: "\(meeting.segmentCount) репл."))
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(MeMeetTheme.textMuted)

                if !meeting.previewText.isEmpty {
                    Text(meeting.previewText)
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .lineLimit(2)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? MeMeetTheme.selectedRowBg : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Right Column: Meeting Detail (Summary & Dual-Channel Transcript)

struct MeetingDetailView: View {
    enum DetailTab: String, CaseIterable {
        case summary = "Summary"
        case transcript = "Transcript"
        case chat = "Chat"

        func title(for language: AppLanguage) -> String {
            switch self {
            case .summary: return L10n.tr("Summary", ru: "Конспект", language: language)
            case .transcript: return L10n.tr("Transcript", ru: "Транскрипт", language: language)
            case .chat: return L10n.tr("Chat", ru: "Чат", language: language)
            }
        }
    }

    @ObservedObject var appState: AppState
    @Environment(\.openWindow) private var openWindow
    var forcedInitialTab: DetailTab? = nil
    @State private var selectedTab: DetailTab = .transcript
    @State private var editableTitle: String = ""
    @State private var editableSummary: String = ""
    @State private var isEditingSummary: Bool = false
    @State private var chatDraft: String = ""
    @State private var editingSegmentId: Int64?
    @State private var segmentDraftText: String = ""
    @State private var remoteRenameInput: String = ""
    @State private var showRenamePopover: Bool = false
    @State private var speakerFilter: String = "ALL"
    @State private var transcriptSearch: String = ""
    @State private var activeSpeakerPopoverSegmentId: Int64?
    @State private var activeBannerPopoverClusterId: String?
    @State private var speakerNameDraft: String = ""
    @State private var rememberVoiceToggle: Bool = true
    @State private var showUnnamedBanner: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            if let meeting = appState.selectedMeeting {
                Group {
                    if selectedTab == .chat {
                        VStack(alignment: .leading, spacing: 14) {
                            meetingHeader(meeting)

                            if appState.isMeetingRecording && appState.activeRecordingMeetingId == meeting.id {
                                liveDualChannelBar
                            } else if hasAudioPlayback(for: meeting) {
                                MeetingAudioPlaybackBar(
                                    playbackStore: appState.playbackStore,
                                    language: appState.appLanguage
                                )
                            }

                            tabBar

                            chatTab(meeting)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 24)
                        .padding(.bottom, 18)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                meetingHeader(meeting)

                                if appState.isMeetingRecording && appState.activeRecordingMeetingId == meeting.id {
                                    liveDualChannelBar
                                } else if hasAudioPlayback(for: meeting) {
                                    MeetingAudioPlaybackBar(
                                        playbackStore: appState.playbackStore,
                                        language: appState.appLanguage
                                    )
                                }

                                if let warning = appState.systemAudioWarning,
                                   appState.isMeetingRecording && appState.activeRecordingMeetingId == meeting.id {
                                    systemAudioWarningCard(warning)
                                }

                                if let banner = appState.lastLearningBanner {
                                    learnedBanner(banner)
                                }

                                if showUnnamedBanner, !unnamedRemoteClusters.isEmpty {
                                    unnamedSpeakersBanner(meeting: meeting)
                                }

                                tabBar

                                switch selectedTab {
                                case .summary:
                                    summaryTab(meeting)
                                case .transcript:
                                    transcriptTab(meeting)
                                case .chat:
                                    EmptyView()
                                }
                            }
                            .padding(24)
                        }
                    }
                }
                .onAppear { syncDrafts(from: meeting) }
                .onChange(of: meeting.id) { _, _ in syncDrafts(from: meeting) }
                .onChange(of: meeting.summaryMarkdown) { _, newVal in
                    if newVal != editableSummary { editableSummary = newVal }
                }
            } else {
                emptyMeetingsState
            }
        }
    }

    private func syncDrafts(from meeting: MeetingRecord) {
        editableTitle = meeting.title
        editableSummary = meeting.summaryMarkdown
        isEditingSummary = false
        editingSegmentId = nil
        activeSpeakerPopoverSegmentId = nil
        activeBannerPopoverClusterId = nil
        speakerFilter = "ALL"
        showUnnamedBanner = true
        if appState.playbackStore.loadedMeetingId != meeting.id {
            appState.playbackStore.prepare(meetingId: meeting.id, audioPath: meeting.audioPath)
        }
        if let forcedInitialTab {
            selectedTab = forcedInitialTab
        } else if appState.isMeetingRecording && appState.activeRecordingMeetingId == meeting.id {
            selectedTab = .transcript
        } else if !meeting.summaryMarkdown.isEmpty {
            selectedTab = .summary
        } else {
            selectedTab = .transcript
        }
    }

    private func hasAudioPlayback(for meeting: MeetingRecord) -> Bool {
        guard !(appState.isMeetingRecording && appState.activeRecordingMeetingId == meeting.id) else {
            return false
        }
        let hasPath = !(meeting.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return appState.playbackStore.loadedMeetingId == meeting.id
            && (appState.playbackStore.duration > 0 || hasPath)
    }

    // MARK: - Header & Live Audio Bar

    private func meetingHeader(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "person.2.wave.2.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(MeMeetTheme.accentBlue)

                TextField(appState.tr("Meeting title", ru: "Название созвона"), text: $editableTitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .frame(minWidth: 140)
                    .layoutPriority(1)
                    .onSubmit {
                        let t = editableTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty && t != meeting.title {
                            appState.updateMeetingMeta(id: meeting.id, title: t)
                        }
                    }

                Spacer(minLength: 8)

                if appState.isRetranscribingMeeting {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(appState.tr("Re-transcribing…", ru: "Перерасшифровка…"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MeMeetTheme.accentBlue)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(MeMeetTheme.accentBlue.opacity(0.14))
                            .overlay(Capsule().stroke(MeMeetTheme.accentBlue.opacity(0.35), lineWidth: 0.8))
                    )
                    .fixedSize()
                }

                Menu {
                    if let audioPath = meeting.audioPath, !audioPath.isEmpty {
                        Button {
                            appState.retranscribeMeeting(meeting)
                        } label: {
                            Label(
                                appState.tr("Re-transcribe & Re-diarize", ru: "Перерасшифровать и разделить спикеров"),
                                systemImage: "waveform.badge.magnifyingglass"
                            )
                        }
                        .disabled(appState.isRetranscribingMeeting)

                        Divider()
                    }

                    Button {
                        appState.copyMeetingToClipboard(meeting: meeting)
                    } label: {
                        Label(appState.tr("Copy", ru: "Копировать"), systemImage: "doc.on.doc")
                    }

                    Button {
                        appState.exportMeetingToFile(meeting: meeting)
                    } label: {
                        Label(appState.tr("Export…", ru: "Экспорт…"), systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button(role: .destructive) {
                        appState.deleteMeeting(meeting)
                    } label: {
                        Label(appState.tr("Delete Document", ru: "Удалить созвон"), systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(appState.tr("Document actions", ru: "Действия с документом"))
            }

            HStack(spacing: 14) {
                Label(formatMeetingDateTime(meeting.startedAt, language: appState.appLanguage), systemImage: "calendar")
                Label(
                    appState.isMeetingRecording && appState.activeRecordingMeetingId == meeting.id
                        ? LLMService.formatTimestamp(Double(appState.meetingElapsedSeconds))
                        : formatMeetingDuration(meeting.durationMs, language: appState.appLanguage),
                    systemImage: "clock"
                )
                Label(meeting.language.uppercased(), systemImage: "globe")
                Label(appState.tr("\(appState.activeMeetingSegments.count) turns", ru: "\(appState.activeMeetingSegments.count) реплик"), systemImage: "text.bubble")
                if !meeting.contextHint.isEmpty {
                    Label(meeting.contextHint, systemImage: "tag")
                        .lineLimit(1)
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(MeMeetTheme.textSecondary)
        }
    }

    private var liveDualChannelBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.isMeetingPaused ? MeMeetTheme.warningAmber : MeMeetTheme.recordRed)
                    .frame(width: 7, height: 7)
                Text("\(appState.isMeetingPaused ? appState.tr("PAUSED", ru: "ПАУЗА") : "REC") \(LLMService.formatTimestamp(Double(appState.meetingElapsedSeconds)))")
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(appState.isMeetingPaused ? MeMeetTheme.warningAmber : .white)
                    .lineLimit(1)
            }
            .fixedSize()

            Rectangle()
                .fill(MeMeetTheme.border)
                .frame(width: 1, height: 16)

            channelMeter(
                icon: appState.isMeetingMicMuted ? "mic.slash.fill" : "mic.fill",
                tooltip: appState.isMeetingMicMuted
                    ? appState.tr("Microphone muted in MeMeet (click to unmute)", ru: "Микрофон заглушен для MeMeet (нажмите, чтобы включить)")
                    : appState.tr("Me (microphone — click to mute in MeMeet)", ru: "Я (микрофон — нажмите, чтобы заглушить для MeMeet)"),
                level: appState.liveMeetingMeLevel,
                color: appState.isMeetingMicMuted ? MeMeetTheme.recordRed : MeMeetTheme.recordGreen,
                isMuted: appState.isMeetingMicMuted
            ) {
                appState.toggleMeetingMicMute()
            }

            channelMeter(
                icon: (appState.isMeetingSystemAudioMuted || !appState.systemAudioActive) ? "speaker.slash.fill" : "speaker.wave.2.fill",
                tooltip: appState.isMeetingSystemAudioMuted
                    ? appState.tr("System audio muted in MeMeet (click to unmute)", ru: "Звук динамиков заглушен для MeMeet (нажмите, чтобы включить)")
                    : (appState.systemAudioActive
                        ? appState.tr("Speakers (system audio — click to mute in MeMeet)", ru: "Собеседники (системный звук — нажмите, чтобы заглушить для MeMeet)")
                        : appState.tr("No system audio access", ru: "Нет доступа к системному звуку")),
                level: appState.liveMeetingRemoteLevel,
                color: appState.isMeetingSystemAudioMuted
                    ? MeMeetTheme.recordRed
                    : (appState.systemAudioActive ? MeMeetTheme.accentBlue : MeMeetTheme.warningAmber),
                isMuted: appState.isMeetingSystemAudioMuted
            ) {
                appState.toggleMeetingSystemAudioMute()
            }

            Spacer(minLength: 8)

            Button {
                appState.toggleMeetingPause()
            } label: {
                Image(systemName: appState.isMeetingPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(appState.isMeetingPaused ? MeMeetTheme.recordGreen : MeMeetTheme.textPrimary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help(appState.isMeetingPaused ? appState.tr("Resume", ru: "Продолжить") : appState.tr("Pause", ru: "Пауза"))

            Button {
                appState.stopMeeting()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9.5))
                    Text(appState.tr("Stop", ru: "Стоп"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(Capsule().fill(MeMeetTheme.recordRed))
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MeMeetTheme.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke((appState.isMeetingPaused ? MeMeetTheme.warningAmber : MeMeetTheme.recordRed).opacity(0.4), lineWidth: 1)
                )
        )
    }

    private func channelMeter(
        icon: String,
        tooltip: String,
        level: Float,
        color: Color,
        isMuted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let trackWidth: CGFloat = 52
        let fillWidth = isMuted ? 5 : max(5, trackWidth * CGFloat(min(1, max(0, level))))
        return Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(color)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.08))
                        .frame(width: trackWidth, height: 5)
                    Capsule()
                        .fill(isMuted ? color.opacity(0.35) : color)
                        .frame(width: fillWidth, height: 5)
                        .animation(.easeOut(duration: 0.1), value: level)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(isMuted ? MeMeetTheme.recordRed.opacity(0.14) : Color.white.opacity(0.04))
            )
            .overlay(
                Capsule().stroke(isMuted ? MeMeetTheme.recordRed.opacity(0.4) : Color.white.opacity(0.06), lineWidth: 0.8)
            )
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }

    private func systemAudioWarningCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "speaker.slash.fill")
                .foregroundStyle(MeMeetTheme.warningAmber)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(appState.tr(
                    "System audio not captured (recording your microphone only)",
                    ru: "Системный звук не захвачен (пишется только ваш микрофон)"
                ))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.warningAmber)
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
            }
            Spacer()
            Button(appState.tr("Open Settings", ru: "Открыть настройки")) {
                appState.openSystemSettings(pane: "Privacy_ListenEvent")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(MeMeetTheme.warningBg)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(MeMeetTheme.warningAmber.opacity(0.35)))
        )
    }

    private func learnedBanner(_ summary: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(MeMeetTheme.waveformGreen)
            Text(appState.tr("Learned from edit: \(summary)", ru: "Выучено из правки: \(summary)"))
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textPrimary)
            Spacer()
            Button { appState.lastLearningBanner = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MeMeetTheme.textMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(MeMeetTheme.infoBg)
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(MeMeetTheme.accentBlue.opacity(0.3)))
        )
    }

    // MARK: - Speaker Clusters & Unnamed Speakers Banner

    private struct ClusterSummary: Identifiable {
        let id: String
        let label: String
        let channel: MeetingChannel
        let profileId: Int64?
        let segmentCount: Int
        let hasEmbeddings: Bool
    }

    private var speakerClusters: [ClusterSummary] {
        var order: [String] = []
        var grouped: [String: [MeetingSegment]] = [:]
        for seg in appState.activeMeetingSegments {
            if grouped[seg.speakerClusterId] == nil { order.append(seg.speakerClusterId) }
            grouped[seg.speakerClusterId, default: []].append(seg)
        }
        return order.compactMap { cid in
            guard let list = grouped[cid], let first = list.first else { return nil }
            return ClusterSummary(
                id: cid,
                label: first.speakerLabel,
                channel: first.channel,
                profileId: first.speakerProfileId,
                segmentCount: list.count,
                hasEmbeddings: list.contains(where: { $0.embedding?.isEmpty == false })
            )
        }
    }

    private var unnamedRemoteClusters: [ClusterSummary] {
        speakerClusters.filter {
            $0.channel == .remote && $0.profileId == nil &&
            ($0.label.hasPrefix("Speaker") || $0.label.hasPrefix("Собеседник"))
        }
    }

    private var hasKnownSpeakersForAutoMatch: Bool {
        if !appState.speakerProfiles.isEmpty { return true }
        return speakerClusters.contains {
            $0.channel == .remote &&
            ($0.profileId != nil || (!$0.label.hasPrefix("Speaker") && !$0.label.hasPrefix("Собеседник")))
        }
    }

    private func unnamedSpeakersBanner(meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "person.wave.2.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MeMeetTheme.warningAmber)
                Text(appState.tr(
                    "Unnamed speakers detected (\(unnamedRemoteClusters.count))",
                    ru: "Найдены безымянные спикеры (\(unnamedRemoteClusters.count))"
                ))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.warningAmber)
                Spacer()
                if hasKnownSpeakersForAutoMatch {
                    Button {
                        activeBannerPopoverClusterId = nil
                        appState.reconcileMeetingSpeakers(meetingId: meeting.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 10))
                            Text(appState.tr("Auto-match", ru: "Сопоставить"))
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule().fill(MeMeetTheme.warningAmber.opacity(0.32))
                                .overlay(Capsule().stroke(MeMeetTheme.warningAmber.opacity(0.55), lineWidth: 0.8))
                        )
                    }
                    .buttonStyle(.plain)
                    .help(appState.tr(
                        "Match unnamed speaker fragments against saved voices and named speakers in this call",
                        ru: "Сопоставить безымянные фрагменты с сохранёнными голосами и названными спикерами этого созвона"
                    ))
                }
                Button { showUnnamedBanner = false } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MeMeetTheme.textMuted)
                }
                .buttonStyle(.plain)
            }
            Text(appState.tr(
                "Click a speaker below to preview their quote, label them, or merge with an existing speaker.",
                ru: "Кликните по спикеру ниже, чтобы посмотреть реплику, подписать его или объединить с уже названным."
            ))
                .font(.system(size: 11.5))
                .foregroundStyle(MeMeetTheme.textSecondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(unnamedRemoteClusters) { cluster in
                        let color = MeMeetTheme.speakerColor(clusterId: cluster.id, channel: cluster.channel)
                        let isPopoverOpen = Binding<Bool>(
                            get: { activeBannerPopoverClusterId == cluster.id },
                            set: { if !$0 { activeBannerPopoverClusterId = nil } }
                        )
                        Button {
                            speakerNameDraft = cluster.label
                            rememberVoiceToggle = cluster.hasEmbeddings
                            activeBannerPopoverClusterId = cluster.id
                        } label: {
                            HStack(spacing: 5) {
                                Circle().fill(color).frame(width: 6, height: 6)
                                Text(cluster.label)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .lineLimit(1)
                                Text("\(cluster.segmentCount)")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(MeMeetTheme.textSecondary)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(Color.white.opacity(0.08))
                                    .overlay(Capsule().stroke(color.opacity(0.55), lineWidth: 1))
                            )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .popover(isPresented: isPopoverOpen, arrowEdge: .bottom) {
                            if let firstSeg = appState.activeMeetingSegments.first(where: { $0.speakerClusterId == cluster.id }) {
                                speakerManagementPopover(
                                    segment: firstSeg,
                                    meeting: meeting,
                                    segmentCount: cluster.segmentCount,
                                    showQuotePreview: true
                                )
                            }
                        }
                    }
                }
                .padding(.vertical, 1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MeMeetTheme.warningBg)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(MeMeetTheme.warningAmber.opacity(0.32)))
        )
    }

    // MARK: - Segmented Tabs (matching Screenshot 2 pill tabs)

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(DetailTab.allCases, id: \.self) { tab in
                let active = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    Text(tab.title(for: appState.appLanguage))
                        .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? MeMeetTheme.textPrimary : MeMeetTheme.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(active ? Color.white.opacity(0.08) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
    }

    // MARK: - Summary Tab

    private func summaryTab(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button {
                    appState.generateMeetingSummary(for: meeting)
                } label: {
                    HStack(spacing: 6) {
                        if appState.isGeneratingSummary {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12))
                        }
                        Text(
                            appState.isGeneratingSummary
                                ? appState.tr("Generating…", ru: "Генерация…")
                                : (meeting.summaryMarkdown.isEmpty
                                    ? appState.tr("Generate Summary", ru: "Сгенерировать конспект")
                                    : appState.tr("Regenerate", ru: "Перегенерировать"))
                        )
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(MeMeetTheme.accentBlue))
                }
                .buttonStyle(.plain)
                .disabled(appState.isGeneratingSummary)

                // Active LLM mode pill
                Button {
                    appState.selectedSettingsTab = .ai
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: appState.llmConfig.meetingSummaryMode == .offlineLocal ? "desktopcomputer" : "cloud")
                            .font(.system(size: 11))
                        Text(llmModeSummaryLabel)
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.05))
                            .overlay(Capsule().stroke(MeMeetTheme.border))
                    )
                }
                .buttonStyle(.plain)
                .help(appState.tr("Configure Offline / Hybrid LLM in Settings", ru: "Настроить Offline / Hybrid LLM в Settings"))

                Spacer()

                if !editableSummary.isEmpty && !appState.isGeneratingSummary {
                    if isEditingSummary {
                        Button(appState.tr("Done", ru: "Готово")) {
                            if editableSummary != meeting.summaryMarkdown {
                                appState.updateMeetingMeta(id: meeting.id, summaryMarkdown: editableSummary)
                            }
                            isEditingSummary = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button {
                            isEditingSummary = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "pencil")
                                    .font(.system(size: 11))
                                Text(appState.tr("Edit", ru: "Править"))
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(MeMeetTheme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(Color.white.opacity(0.05))
                                    .overlay(Capsule().stroke(MeMeetTheme.border))
                            )
                        }
                        .buttonStyle(.plain)
                        .help(appState.tr("Edit Markdown manually", ru: "Редактировать Markdown вручную"))
                    }
                }
            }

            if let err = appState.summaryError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(MeMeetTheme.warningAmber)
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                    Spacer()
                    Button(appState.tr("AI Settings", ru: "Настройки AI")) {
                        appState.selectedSettingsTab = .ai
                        openWindow(id: "settings")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(MeMeetTheme.warningBg)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(MeMeetTheme.warningAmber.opacity(0.35)))
                )
            }

            if appState.isGeneratingSummary {
                HStack(spacing: 9) {
                    ProgressView()
                        .controlSize(.mini)
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                    Text(
                        appState.streamingMeetingSummaryText.isEmpty
                            ? appState.tr("Generating summary…", ru: "Генерация конспекта…")
                            : appState.tr("Streaming summary…", ru: "Потоковая генерация конспекта…")
                    )
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        appState.cancelMeetingSummaryStream()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9))
                            Text(appState.tr("Stop", ru: "Стоп"))
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(MeMeetTheme.recordRed)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(MeMeetTheme.recordRed.opacity(0.14))
                                .overlay(Capsule().stroke(MeMeetTheme.recordRed.opacity(0.4), lineWidth: 0.8))
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(MeMeetTheme.infoBg.opacity(0.75))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(MeMeetTheme.accentBlue.opacity(0.32), lineWidth: 0.8)
                        )
                )

                if !appState.streamingMeetingSummaryText.isEmpty {
                    MarkdownSummaryView(markdown: appState.streamingMeetingSummaryText)
                        .padding(.top, 4)
                } else if !editableSummary.isEmpty {
                    MarkdownSummaryView(markdown: editableSummary)
                        .opacity(0.45)
                        .padding(.top, 4)
                }
            } else if editableSummary.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 28))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(appState.tr("No summary yet", ru: "Конспект ещё не создан"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text(appState.tr(
                        "Click \"Generate Summary\" to extract key decisions and action items using local Ollama/MLX or a cloud API.",
                        ru: "Нажмите «Сгенерировать конспект», чтобы получить выжимку, решения и Action Items через локальную Ollama/MLX или облачный API."
                    ))
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(MeMeetTheme.cardBg.opacity(0.6))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(MeMeetTheme.border))
                )
            } else if isEditingSummary {
                TextEditor(text: $editableSummary)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(14)
                    .frame(minHeight: 340)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(MeMeetTheme.cardBg)
                            .overlay(RoundedRectangle(cornerRadius: 11).stroke(MeMeetTheme.accentBlue.opacity(0.45)))
                    )
            } else {
                MarkdownSummaryView(markdown: editableSummary)
                    .padding(.top, 4)
            }
        }
    }

    private var llmModeSummaryLabel: String {
        switch appState.llmConfig.meetingSummaryMode {
        case .off: return appState.tr("LLM off", ru: "LLM выключена")
        case .offlineLocal: return "Offline · \(appState.llmConfig.localModel)"
        case .cloudHybrid: return "Hybrid · \(appState.llmConfig.cloudModel)"
        }
    }

    private var activeChatModelLabel: String {
        let mode: LLMProcessingMode = appState.llmConfig.meetingSummaryMode != .off
            ? appState.llmConfig.meetingSummaryMode
            : appState.llmConfig.dictationMode
        switch mode {
        case .off: return appState.tr("No model configured", ru: "Модель не подключена")
        case .offlineLocal: return "Offline · \(appState.llmConfig.localModel)"
        case .cloudHybrid: return "Hybrid · \(appState.llmConfig.cloudModel)"
        }
    }

    // MARK: - Chat Tab

    private var chatStarters: [String] {
        if appState.appLanguage == .russian {
            return [
                "Какие главные темы обсуждались?",
                "Какие есть задачи и action items?",
                "Выдели ключевые решения и выводы"
            ]
        }
        return [
            "What were the main topics discussed?",
            "What are the action items and next steps?",
            "Summarize the key decisions and takeaways"
        ]
    }

    private func chatTab(_ meeting: MeetingRecord) -> some View {
        let activeThread = appState.activeMeetingChatThreads.first { $0.id == appState.selectedChatThreadId }
        let canSend = !chatDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !appState.isSendingChatMessage

        return VStack(alignment: .leading, spacing: 10) {
            // Top bar: Chat selector + New Chat + Active LLM model pill
            HStack(spacing: 8) {
                Menu {
                    if appState.activeMeetingChatThreads.isEmpty {
                        Text(appState.tr("No saved chats", ru: "Нет сохранённых чатов"))
                    } else {
                        ForEach(appState.activeMeetingChatThreads) { thread in
                            Button {
                                appState.selectChatThread(id: thread.id)
                            } label: {
                                if thread.id == appState.selectedChatThreadId {
                                    Label(thread.title, systemImage: "checkmark")
                                } else {
                                    Text(thread.title)
                                }
                            }
                        }
                    }

                    if let activeThread {
                        Divider()
                        Button(role: .destructive) {
                            appState.deleteChatThread(activeThread)
                        } label: {
                            Label(appState.tr("Delete this chat", ru: "Удалить этот чат"), systemImage: "trash")
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 11.5))
                        Text(activeThread?.title ?? appState.tr("New Chat", ru: "Новый чат"))
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .frame(maxWidth: 180, alignment: .leading)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textMuted)
                    }
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(MeMeetTheme.border))
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Button {
                    appState.createNewChatThread(for: meeting.id)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                        Text(appState.tr("New Chat", ru: "Новый чат"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.white.opacity(0.06))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(MeMeetTheme.border))
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()

                Spacer()

                Button {
                    appState.selectedSettingsTab = .ai
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: appState.llmConfig.meetingSummaryMode == .offlineLocal ? "desktopcomputer" : "cloud")
                            .font(.system(size: 10.5))
                        Text(activeChatModelLabel)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.05))
                            .overlay(Capsule().stroke(MeMeetTheme.border))
                    )
                }
                .buttonStyle(.plain)
                .help(appState.tr("Configure model in Settings → AI & Models", ru: "Настроить модель в Settings → AI и модели"))
            }

            // Clean frameless Chat surface sitting directly on the main dark background
            VStack(spacing: 0) {
                Rectangle()
                    .fill(MeMeetTheme.border)
                    .frame(height: 1)

                // Document scope pill row
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(meeting.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color(hex: 0xC084FC))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(hex: 0xA855F7).opacity(0.18))
                    )

                    Spacer()

                    if let usage = appState.activeChatUsage {
                        chatCacheStatusPill(usage)
                    }

                    Text(appState.tr(
                        "\(appState.activeMeetingSegments.count) turns in context",
                        ru: "\(appState.activeMeetingSegments.count) реплик в контексте"
                    ))
                        .font(.system(size: 11))
                        .foregroundStyle(MeMeetTheme.textMuted)
                }
                .padding(.vertical, 10)

                Rectangle()
                    .fill(MeMeetTheme.border)
                    .frame(height: 1)

                // Conversation body or Vertically Centered Empty starter state
                if appState.activeChatMessages.isEmpty && !appState.isSendingChatMessage {
                    VStack(spacing: 12) {
                        Spacer(minLength: 12)

                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: 30, weight: .regular))
                            .foregroundStyle(MeMeetTheme.textMuted)

                        Text(appState.tr("Start a Conversation", ru: "Начните диалог"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textPrimary)

                        Text(appState.tr(
                            "Ask anything about this meeting…",
                            ru: "Задайте любой вопрос по содержанию этого созвона…"
                        ))
                            .font(.system(size: 12))
                            .foregroundStyle(MeMeetTheme.textSecondary)

                        VStack(spacing: 6) {
                            ForEach(chatStarters, id: \.self) { prompt in
                                Button {
                                    appState.sendMeetingChatMessage(prompt, for: meeting)
                                } label: {
                                    HStack {
                                        Text(prompt)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.92))
                                        Spacer()
                                        Image(systemName: "arrow.right.circle")
                                            .font(.system(size: 14))
                                            .foregroundStyle(MeMeetTheme.textSecondary)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: 540)
                        .padding(.top, 10)

                        Spacer(minLength: 12)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                ForEach(appState.activeChatMessages) { msg in
                                    chatMessageRow(msg)
                                        .id(msg.id)
                                }

                                if appState.isSendingChatMessage {
                                    if !appState.streamingMeetingChatText.isEmpty {
                                        VStack(alignment: .leading, spacing: 8) {
                                            MarkdownSummaryView(markdown: appState.streamingMeetingChatText)

                                            HStack(spacing: 6) {
                                                ProgressView()
                                                    .controlSize(.mini)
                                                Text(appState.tr("Streaming…", ru: "Генерация ответа…"))
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundStyle(MeMeetTheme.textMuted)
                                                Spacer()
                                            }
                                        }
                                        .padding(12)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(
                                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                .fill(Color.white.opacity(0.04))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                        .stroke(MeMeetTheme.accentBlue.opacity(0.35), lineWidth: 1)
                                                )
                                        )
                                        .id("chat_streaming")
                                    } else {
                                        HStack(spacing: 8) {
                                            ProgressView()
                                                .controlSize(.small)
                                            Text(appState.tr("Thinking…", ru: "Думаю…"))
                                                .font(.system(size: 12))
                                                .foregroundStyle(MeMeetTheme.textSecondary)
                                        }
                                        .padding(.vertical, 4)
                                        .id("chat_thinking")
                                    }
                                }

                                Color.clear
                                    .frame(height: 2)
                                    .id("chat_bottom")
                            }
                            .padding(.vertical, 14)
                        }
                        .onChange(of: appState.activeChatMessages.count) { _, _ in
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo("chat_bottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: appState.isSendingChatMessage) { _, _ in
                            proxy.scrollTo("chat_bottom", anchor: .bottom)
                        }
                        .onChange(of: appState.streamingMeetingChatText) { _, newValue in
                            if !newValue.isEmpty {
                                proxy.scrollTo("chat_bottom", anchor: .bottom)
                            }
                        }
                    }
                }

                if let err = appState.chatError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MeMeetTheme.warningAmber)
                        Text(err)
                            .font(.system(size: 11.5))
                            .foregroundStyle(MeMeetTheme.textPrimary)
                            .lineLimit(3)
                        Spacer()
                        Button(appState.tr("AI Settings", ru: "Настройки AI")) {
                            appState.selectedSettingsTab = .ai
                            openWindow(id: "settings")
                            NSApp.activate(ignoringOtherApps: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(MeMeetTheme.warningBg)
                }

                Rectangle()
                    .fill(MeMeetTheme.border)
                    .frame(height: 1)

                // Pinned, unclipped Composer Bar
                HStack(alignment: .bottom, spacing: 10) {
                    TextField(appState.tr("Ask about this meeting…", ru: "Спросить по этому созвону…"), text: $chatDraft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .lineLimit(1...5)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.white.opacity(0.03))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(MeMeetTheme.strongBorder, lineWidth: 1)
                                )
                        )
                        .onSubmit {
                            submitChatDraft(for: meeting)
                        }

                    if appState.isSendingChatMessage {
                        Button {
                            appState.cancelMeetingChatStream()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(
                                    Circle().fill(MeMeetTheme.recordRed)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(appState.tr("Stop generating", ru: "Остановить генерацию"))
                    } else {
                        Button {
                            submitChatDraft(for: meeting)
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(canSend ? .white : MeMeetTheme.textMuted)
                                .frame(width: 34, height: 34)
                                .background(
                                    Circle().fill(canSend ? MeMeetTheme.accentBlue : Color.white.opacity(0.08))
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)
                        .help(appState.tr("Send (Enter)", ru: "Отправить (Enter)"))
                    }
                }
                .padding(.top, 10)
            }
        }
    }

    @ViewBuilder
    private func chatCacheStatusPill(_ usage: LLMUsageStats) -> some View {
        let pct = Int((usage.cacheHitRatio * 100).rounded())
        let tooltip = appState.tr(
            "Input: \(usage.inputTokens) tok · Cached: \(usage.cachedInputTokens) tok · Written: \(usage.cacheWriteTokens) tok · Output: \(usage.outputTokens) tok",
            ru: "Вход: \(usage.inputTokens) ток. · Из кэша: \(usage.cachedInputTokens) ток. · Записано в кэш: \(usage.cacheWriteTokens) ток. · Ответ: \(usage.outputTokens) ток."
        )

        if usage.cachedInputTokens > 0 {
            HStack(spacing: 4) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 9))
                Text(appState.tr("\(pct)% cached", ru: "Кэш \(pct)%"))
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(MeMeetTheme.recordGreen)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(MeMeetTheme.recordGreen.opacity(0.14))
            )
            .help(tooltip)
        } else if usage.cacheWriteTokens > 0 {
            HStack(spacing: 4) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 9))
                Text(appState.tr("Cache warmed", ru: "Кэш создан"))
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(MeMeetTheme.accentBlue)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(MeMeetTheme.accentBlue.opacity(0.14))
            )
            .help(tooltip)
        }
    }

    private func submitChatDraft(for meeting: MeetingRecord) {
        let text = chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !appState.isSendingChatMessage else { return }
        chatDraft = ""
        appState.sendMeetingChatMessage(text, for: meeting)
    }

    @ViewBuilder
    private func chatMessageRow(_ message: MeetingChatMessage) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 48)
                Text(message.text)
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(MeMeetTheme.accentBlue.opacity(0.88))
                    )
                    .textSelection(.enabled)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                MarkdownSummaryView(markdown: message.text)

                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(message.text, forType: .string)
                        appState.showHUDToast(appState.tr("Response copied", ru: "Ответ скопирован"))
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                            Text(appState.tr("Copy", ru: "Копировать"))
                                .font(.system(size: 10.5))
                        }
                        .foregroundStyle(MeMeetTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.white.opacity(0.035))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(MeMeetTheme.border.opacity(0.7))
                    )
            )
        }
    }

    // MARK: - Transcript Tab (Clean Editorial Timeline with Vertical Speaker Bars)

    private var distinctSpeakers: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for seg in appState.activeMeetingSegments {
            if !seen.contains(seg.speakerLabel) {
                seen.insert(seg.speakerLabel)
                out.append(seg.speakerLabel)
            }
        }
        return out
    }

    private var filteredSegments: [MeetingSegment] {
        let q = transcriptSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return appState.activeMeetingSegments.filter { seg in
            let matchesSpeaker = (speakerFilter == "ALL") || (seg.speakerLabel == speakerFilter)
            let matchesQuery = q.isEmpty || seg.displayText.lowercased().contains(q) || seg.speakerLabel.lowercased().contains(q)
            return matchesSpeaker && matchesQuery
        }
    }

    private func transcriptTab(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // Toolbar: All Speakers filter + Search transcript + Rename speaker (matching Screenshot 2)
            HStack(spacing: 10) {
                Menu {
                    Button {
                        speakerFilter = "ALL"
                    } label: {
                        if speakerFilter == "ALL" {
                            Label(appState.tr("All Speakers", ru: "Все спикеры"), systemImage: "checkmark")
                        } else {
                            Text(appState.tr("All Speakers", ru: "Все спикеры"))
                        }
                    }
                    if !distinctSpeakers.isEmpty {
                        Divider()
                        ForEach(distinctSpeakers, id: \.self) { name in
                            Button {
                                speakerFilter = name
                            } label: {
                                if speakerFilter == name {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(name)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "person.2")
                            .font(.system(size: 12))
                        Text(speakerFilter == "ALL" ? appState.tr("All Speakers", ru: "Все спикеры") : speakerFilter)
                            .font(.system(size: 12.5, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textMuted)
                    }
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Color.white.opacity(0.05))
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                InstantTextField(
                    placeholder: appState.tr("Search transcript", ru: "Поиск по транскрипту"),
                    text: $transcriptSearch,
                    iconName: "magnifyingglass",
                    iconSize: 11.5,
                    fontSize: 12.5,
                    horizontalPadding: 9,
                    height: 26,
                    showClearButton: true
                )
                .frame(maxWidth: 210)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color.white.opacity(0.05))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border))
                )

                Spacer()

                Button {
                    remoteRenameInput = appState.activeMeetingSegments.first(where: { $0.channel == .remote })?.speakerLabel
                        ?? MeetingChannel.remote.defaultSpeakerLabel
                    showRenamePopover.toggle()
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help(appState.tr("Rename remote speaker", ru: "Переименовать собеседника"))
                .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(appState.tr("Rename remote speaker", ru: "Переименовать собеседника"))
                            .font(.system(size: 12.5, weight: .semibold))
                        TextField(appState.tr("e.g. Alex", ru: "Например: Саша"), text: $remoteRenameInput)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 200)
                            .onSubmit {
                                appState.renameMeetingSpeaker(meetingId: meeting.id, channel: .remote, newName: remoteRenameInput)
                                speakerFilter = "ALL"
                                showRenamePopover = false
                            }
                        HStack {
                            Spacer()
                            Button(appState.tr("Save", ru: "Сохранить")) {
                                appState.renameMeetingSpeaker(meetingId: meeting.id, channel: .remote, newName: remoteRenameInput)
                                speakerFilter = "ALL"
                                showRenamePopover = false
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(14)
                }
            }

            if filteredSegments.isEmpty && appState.liveMeetingMePartial.isEmpty && appState.liveMeetingRemotePartial.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 26))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(
                        appState.isMeetingRecording
                            ? appState.tr("Listening to microphone & system audio…", ru: "Слушаю микрофон и системный звук…")
                            : appState.tr("No matching turns", ru: "Нет реплик по фильтру")
                    )
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 44)
            } else {
                LazyVStack(alignment: .leading, spacing: 11) {
                    ForEach(filteredSegments) { segment in
                        segmentRow(segment, meeting: meeting)
                    }

                    // Live streaming partials during active meeting
                    if appState.isMeetingRecording && appState.activeRecordingMeetingId == meeting.id {
                        if !appState.liveMeetingMePartial.isEmpty {
                            livePartialRow(channel: .me, text: appState.liveMeetingMePartial)
                        }
                        if !appState.liveMeetingRemotePartial.isEmpty {
                            livePartialRow(channel: .remote, text: appState.liveMeetingRemotePartial)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func segmentRow(_ segment: MeetingSegment, meeting: MeetingRecord) -> some View {
        let isEditing = editingSegmentId == segment.id
        let audioAvailable = hasAudioPlayback(for: meeting)
        let isActive = audioAvailable && appState.playbackStore.isSegmentActive(segment)
        let baseBarColor = MeMeetTheme.speakerColor(clusterId: segment.speakerClusterId, channel: segment.channel)
        let barColor = isActive ? MeMeetTheme.accentBlue : baseBarColor
        let isSpeakerPopoverOpen = Binding<Bool>(
            get: { activeSpeakerPopoverSegmentId == segment.id },
            set: { if !$0 { activeSpeakerPopoverSegmentId = nil } }
        )

        return VStack(alignment: .leading, spacing: 4) {
            // Compact clickable timestamp · clickable speaker label line
            HStack(spacing: 5) {
                SegmentTimestampBadge(
                    startSec: segment.startSec,
                    audioAvailable: audioAvailable,
                    isActive: isActive,
                    isPlaying: appState.playbackStore.isPlaying,
                    language: appState.appLanguage
                ) {
                    appState.playbackStore.seek(to: segment.startSec, autoPlay: true)
                }

                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(MeMeetTheme.textMuted)

                Button {
                    speakerNameDraft = segment.speakerLabel
                    let clusterHasEmb = appState.activeMeetingSegments
                        .contains { $0.speakerClusterId == segment.speakerClusterId && ($0.embedding?.isEmpty == false) }
                    rememberVoiceToggle = segment.channel == .remote && clusterHasEmb
                    activeSpeakerPopoverSegmentId = segment.id
                } label: {
                    HStack(spacing: 4) {
                        Text(segment.speakerLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isActive ? MeMeetTheme.textPrimary : MeMeetTheme.textSecondary)
                        if segment.speakerProfileId != nil {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(baseBarColor)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help(appState.tr("Click to rename, merge, or remember voice", ru: "Нажмите, чтобы переименовать, объединить или запомнить голос"))
                .popover(isPresented: isSpeakerPopoverOpen, arrowEdge: .bottom) {
                    speakerManagementPopover(segment: segment, meeting: meeting)
                }

                if segment.editedText != nil {
                    Text(appState.tr("· Edited", ru: "· Изменено"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                }
                Spacer()
            }

            // Left vertical accent bar + compact 12.5pt transcript text
            HStack(alignment: .top, spacing: 10) {
                Capsule()
                    .fill(isActive ? MeMeetTheme.accentBlue : barColor.opacity(0.88))
                    .frame(width: isActive ? 3.5 : 2.5)
                    .padding(.vertical, 2)

                if isEditing {
                    VStack(alignment: .trailing, spacing: 7) {
                        TextField("", text: $segmentDraftText, axis: .vertical)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .foregroundStyle(MeMeetTheme.textPrimary)
                            .padding(8)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(Color.white.opacity(0.05))
                                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.accentBlue.opacity(0.6)))
                            )
                        HStack(spacing: 8) {
                            Button(appState.tr("Cancel", ru: "Отмена")) {
                                editingSegmentId = nil
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5))
                            .foregroundStyle(MeMeetTheme.textSecondary)

                            Button {
                                appState.saveMeetingSegmentEdit(segment: segment, editedText: segmentDraftText)
                                editingSegmentId = nil
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "sparkles").font(.system(size: 10))
                                    Text(appState.tr("Save & Learn", ru: "Сохранить и обучить"))
                                }
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 6).fill(MeMeetTheme.accentBlue))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    Text(segment.displayText)
                        .font(.system(size: 12.5, weight: .regular))
                        .lineSpacing(2.5)
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            segmentDraftText = segment.displayText
                            editingSegmentId = segment.id
                        }
                        .help(appState.tr("Click to edit and train dictionary", ru: "Кликните, чтобы исправить и обучить словарь"))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? MeMeetTheme.accentBlue.opacity(0.12) : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(isActive ? MeMeetTheme.accentBlue.opacity(0.38) : Color.clear, lineWidth: 1)
                )
        )
        .animation(.easeInOut(duration: 0.16), value: isActive)
    }

    private func speakerManagementPopover(
        segment: MeetingSegment,
        meeting: MeetingRecord,
        segmentCount: Int? = nil,
        showQuotePreview: Bool = false
    ) -> some View {
        let clusterHasEmb = appState.activeMeetingSegments
            .contains { $0.speakerClusterId == segment.speakerClusterId && ($0.embedding?.isEmpty == false) }
        let otherClusters = speakerClusters
            .filter { $0.id != segment.speakerClusterId }
            .sorted { lhs, rhs in
                let lhsNamed = lhs.profileId != nil || (!lhs.label.hasPrefix("Speaker") && !lhs.label.hasPrefix("Собеседник"))
                let rhsNamed = rhs.profileId != nil || (!rhs.label.hasPrefix("Speaker") && !rhs.label.hasPrefix("Собеседник"))
                if lhsNamed != rhsNamed { return lhsNamed }
                return lhs.segmentCount > rhs.segmentCount
            }
        let dismissPopover = {
            activeSpeakerPopoverSegmentId = nil
            activeBannerPopoverClusterId = nil
        }

        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(appState.tr("Speaker: \(segment.speakerLabel)", ru: "Спикер: \(segment.speakerLabel)"))
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if let segmentCount {
                    Text(appState.tr("\(segmentCount) turns", ru: "\(segmentCount) репл."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if showQuotePreview {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(LLMService.formatTimestamp(segment.startSec)) · «\(segment.displayText)»")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(width: 240, alignment: .leading)
                    Button {
                        selectedTab = .transcript
                        speakerFilter = segment.speakerLabel
                        dismissPopover()
                    } label: {
                        Label(
                            appState.tr("Filter in transcript", ru: "Показать в транскрипте"),
                            systemImage: "line.3.horizontal.decrease.circle"
                        )
                        .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.link)
                }
            }

            TextField(appState.tr("Speaker name (e.g. Alex)", ru: "Имя спикера (напр. Саша)"), text: $speakerNameDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .onSubmit {
                    appState.renameSpeakerCluster(
                        meetingId: meeting.id,
                        clusterId: segment.speakerClusterId,
                        newName: speakerNameDraft,
                        rememberVoice: rememberVoiceToggle && clusterHasEmb
                    )
                    speakerFilter = "ALL"
                    dismissPopover()
                }

            if segment.channel == .remote {
                Toggle(appState.tr("Remember voice (recognize in future calls)", ru: "Запомнить голос (узнавать в будущем)"), isOn: $rememberVoiceToggle)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .disabled(!clusterHasEmb)
                if !clusterHasEmb {
                    Text(appState.tr(
                        "Not enough long utterances (>0.6s) to save a voice profile.",
                        ru: "Недостаточно длинных фраз (>0.6 с) для голосового профиля."
                    ))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 240, alignment: .leading)
                }
            }

            if !otherClusters.isEmpty {
                Divider()

                Menu(appState.tr("Merge \"\(segment.speakerLabel)\" with…", ru: "Объединить «\(segment.speakerLabel)» с…")) {
                    ForEach(otherClusters) { target in
                        Button("\(target.label) (\(target.segmentCount))") {
                            appState.mergeSpeakerClusters(
                                meetingId: meeting.id,
                                sourceClusterId: segment.speakerClusterId,
                                targetClusterId: target.id
                            )
                            speakerFilter = "ALL"
                            dismissPopover()
                        }
                    }
                }
                .controlSize(.small)

                if !showQuotePreview {
                    Menu(appState.tr("Reassign only this turn →", ru: "Переназначить только эту реплику →")) {
                        ForEach(otherClusters) { target in
                            Button("\(target.label) (\(target.segmentCount))") {
                                appState.reassignSegmentSpeaker(
                                    segment: segment,
                                    targetClusterId: target.id,
                                    targetLabel: target.label,
                                    targetProfileId: target.profileId
                                )
                                dismissPopover()
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }

            HStack {
                Spacer()
                Button(appState.tr("Cancel", ru: "Отмена")) { dismissPopover() }
                    .controlSize(.small)
                Button(appState.tr("Save", ru: "Сохранить")) {
                    appState.renameSpeakerCluster(
                        meetingId: meeting.id,
                        clusterId: segment.speakerClusterId,
                        newName: speakerNameDraft,
                        rememberVoice: rememberVoiceToggle && clusterHasEmb
                    )
                    speakerFilter = "ALL"
                    dismissPopover()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(speakerNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
    }

    private func livePartialRow(channel: MeetingChannel, text: String) -> some View {
        let barColor = channel == .me ? MeMeetTheme.recordGreen : MeMeetTheme.accentBlue
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(barColor).frame(width: 6, height: 6)
                Text("\(channel.defaultSpeakerLabel) · \(appState.tr("speaking…", ru: "говорит…"))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(barColor.opacity(0.9))
            }
            HStack(alignment: .top, spacing: 10) {
                Capsule()
                    .fill(barColor.opacity(0.45))
                    .frame(width: 2.5)
                    .padding(.vertical, 2)
                Text(text)
                    .font(.system(size: 12.5))
                    .lineSpacing(2.5)
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var emptyMeetingsState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "person.2.wave.2.fill")
                .font(.system(size: 40))
                .foregroundStyle(MeMeetTheme.accentBlue.opacity(0.85))
            Text(appState.tr("Dual-Channel Meeting Recording", ru: "Двухканальная запись созвонов"))
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(MeMeetTheme.textPrimary)
            Text(appState.tr(
                "MeMeet captures your microphone (\"Me\") and system audio (\"Speaker\") simultaneously using native macOS Core Audio Process Tap — no BlackHole or Screen Recording needed.",
                ru: "MeMeet одновременно слушает ваш микрофон («Я») и системный звук («Собеседник») через нативный macOS Core Audio Process Tap — без BlackHole и записи экрана."
            ))
                .font(.system(size: 13))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            Button {
                appState.startMeeting()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "record.circle")
                    Text(appState.tr("Start Meeting Recording", ru: "Начать запись созвона"))
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Capsule().fill(MeMeetTheme.recordGreen))
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(32)
    }
}

private func formatMeetingTime(_ date: Date) -> String {
    let df = DateFormatter()
    df.dateFormat = "HH:mm"
    return df.string(from: date)
}

private func formatMeetingDateTime(_ date: Date, language: AppLanguage) -> String {
    let df = DateFormatter()
    df.locale = language.locale
    df.dateFormat = language == .russian ? "d MMM yyyy, HH:mm" : "MMM d, yyyy 'at' HH:mm"
    return df.string(from: date)
}

// MARK: - Rich Markdown Renderer for Meeting Summary

private struct MarkdownSummaryView: View {
    let markdown: String

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String, isLead: Bool)
        case bullet(id: Int, indent: Int, text: String)
        case checkbox(id: Int, checked: Bool, text: String)
        case numbered(id: Int, number: String, text: String)
        case quote(id: Int, text: String)
        case divider(id: Int)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .paragraph(let id, _, _),
                 .bullet(let id, _, _),
                 .checkbox(let id, _, _),
                 .numbered(let id, _, _),
                 .quote(let id, _),
                 .divider(let id):
                return id
            }
        }
    }

    var body: some View {
        let blocks = parseBlocks(markdown)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let text):
                    headingView(level: level, text: text)
                case .paragraph(_, let text, let isLead):
                    inlineMarkdownText(text)
                        .font(.system(size: isLead ? 13.5 : 13))
                        .lineSpacing(4)
                        .foregroundStyle(isLead ? MeMeetTheme.textPrimary : MeMeetTheme.textPrimary.opacity(0.9))
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .bullet(_, let indent, let text):
                    HStack(alignment: .top, spacing: 9) {
                        Circle()
                            .fill(indent == 0 ? MeMeetTheme.accentBlue.opacity(0.75) : MeMeetTheme.textMuted)
                            .frame(width: indent == 0 ? 5 : 4, height: indent == 0 ? 5 : 4)
                            .padding(.top, 7)
                        inlineMarkdownText(text)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.92))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(indent) * 16 + 2)
                case .checkbox(_, let checked, let text):
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 13))
                            .foregroundStyle(checked ? MeMeetTheme.recordGreen : MeMeetTheme.accentBlue.opacity(0.85))
                            .padding(.top, 2)
                        inlineMarkdownText(text)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(checked ? MeMeetTheme.textSecondary : MeMeetTheme.textPrimary.opacity(0.92))
                            .strikethrough(checked, color: MeMeetTheme.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 2)
                case .numbered(_, let number, let text):
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(number).")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MeMeetTheme.textSecondary)
                            .frame(minWidth: 18, alignment: .trailing)
                            .padding(.top, 0.5)
                        inlineMarkdownText(text)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.92))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .quote(_, let text):
                    HStack(alignment: .top, spacing: 10) {
                        Capsule()
                            .fill(MeMeetTheme.accentBlue.opacity(0.55))
                            .frame(width: 2.5)
                        inlineMarkdownText(text)
                            .font(.system(size: 12.5))
                            .lineSpacing(3)
                            .foregroundStyle(MeMeetTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
                case .divider:
                    Rectangle()
                        .fill(MeMeetTheme.border)
                        .frame(height: 1)
                        .padding(.vertical, 6)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: 720, alignment: .leading)
    }

    @ViewBuilder
    private func headingView(level: Int, text: String) -> some View {
        let icon = sectionIcon(for: text)
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(icon.color)
            }
            Text(text)
                .font(.system(size: level <= 2 ? 14.5 : 13.5, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary)
        }
        .padding(.top, 10)
        .padding(.bottom, 1)
    }

    private func sectionIcon(for title: String) -> (name: String, color: Color)? {
        let low = title.lowercased()
        if low.contains("action") || low.contains("задач") || low.contains("шаг") {
            return ("checklist", MeMeetTheme.recordGreen)
        }
        if low.contains("решен") || low.contains("decision") || low.contains("итог") {
            return ("checkmark.seal.fill", MeMeetTheme.accentBlue)
        }
        if low.contains("вопрос") || low.contains("question") || low.contains("риск") {
            return ("questionmark.circle", MeMeetTheme.warningAmber)
        }
        if low.contains("детал") || low.contains("контекст") || low.contains("detail") || low.contains("note") {
            return ("text.alignleft", MeMeetTheme.textSecondary)
        }
        return nil
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        if let attr = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(raw)
    }

    private func parseBlocks(_ text: String) -> [Block] {
        var result: [Block] = []
        var nextId = 0
        var seenHeading = false
        var paragraphLines: [String] = []

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            let joined = paragraphLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.paragraph(id: nextId, text: joined, isLead: !seenHeading))
                nextId += 1
            }
            paragraphLines.removeAll()
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let leadingSpaces = rawLine.prefix { $0 == " " || $0 == "\t" }.count
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                result.append(.divider(id: nextId))
                nextId += 1
                continue
            }

            // Headings (#, ##, ###)
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix { $0 == "#" }.count
                let after = trimmed.dropFirst(hashes)
                if hashes >= 1 && hashes <= 4 && after.first == " " {
                    flushParagraph()
                    let title = after.trimmingCharacters(in: .whitespaces)
                    // Drop redundant leading "Краткое резюме" / "Summary" heading
                    let low = title.lowercased()
                    let isRedundantLead = result.isEmpty && (
                        low == "краткое резюме" || low == "резюме" || low == "summary" || low == "brief summary" || low == "overview"
                    )
                    if !isRedundantLead {
                        seenHeading = true
                        result.append(.heading(id: nextId, level: hashes, text: title))
                        nextId += 1
                    }
                    continue
                }
            }

            // Checkboxes: - [ ] or - [x]
            if trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("* [ ] ") {
                flushParagraph()
                result.append(.checkbox(id: nextId, checked: false, text: String(trimmed.dropFirst(6))))
                nextId += 1
                continue
            }
            if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") || trimmed.hasPrefix("* [x] ") || trimmed.hasPrefix("* [X] ") {
                flushParagraph()
                result.append(.checkbox(id: nextId, checked: true, text: String(trimmed.dropFirst(6))))
                nextId += 1
                continue
            }

            // Bullets: - , * , •
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                let indent = min(2, leadingSpaces / 2)
                result.append(.bullet(id: nextId, indent: indent, text: String(trimmed.dropFirst(2))))
                nextId += 1
                continue
            }

            // Numbered list: 1. ...
            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed[..<dotIdx].allSatisfy(\.isNumber) {
                let afterDot = trimmed.index(after: dotIdx)
                if afterDot < trimmed.endIndex && trimmed[afterDot] == " " {
                    flushParagraph()
                    let num = String(trimmed[..<dotIdx])
                    let body = String(trimmed[trimmed.index(after: afterDot)...])
                    result.append(.numbered(id: nextId, number: num, text: body))
                    nextId += 1
                    continue
                }
            }

            // Blockquote: > ...
            if trimmed.hasPrefix("> ") {
                flushParagraph()
                result.append(.quote(id: nextId, text: String(trimmed.dropFirst(2))))
                nextId += 1
                continue
            }

            paragraphLines.append(trimmed)
        }
        flushParagraph()
        return result
    }
}

private func formatMeetingDuration(_ ms: Int, language: AppLanguage) -> String {
    let sec = max(1, ms / 1000)
    if sec < 60 { return language == .russian ? "\(sec)с" : "\(sec)s" }
    let m = sec / 60
    let s = sec % 60
    return language == .russian ? "\(m)м \(s)с" : "\(m)m \(s)s"
}

// MARK: - Inline Meeting Audio Playback Bar (@Observable-isolated)

private struct MeetingAudioPlaybackBar: View {
    let playbackStore: MeetingPlaybackStore
    let language: AppLanguage

    @State private var isScrubbing: Bool = false
    @State private var scrubTime: Double = 0

    private var speedLabel: String {
        let rate = playbackStore.playbackRate
        if rate < 1.25 { return "1×" }
        if rate < 1.75 { return "1.5×" }
        return "2×"
    }

    private func nextSpeedRate(from current: Float) -> Float {
        if current < 1.25 { return 1.5 }
        if current < 1.75 { return 2.0 }
        return 1.0
    }

    var body: some View {
        let maxDuration = max(playbackStore.duration, 1)
        let displayedTime = isScrubbing
            ? scrubTime
            : min(max(playbackStore.currentTime, 0), maxDuration)

        let sliderBinding = Binding<Double>(
            get: { displayedTime },
            set: { newValue in
                scrubTime = newValue
                playbackStore.seek(to: newValue)
            }
        )

        HStack(spacing: 10) {
            Button {
                playbackStore.togglePlayPause()
            } label: {
                Image(systemName: playbackStore.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .offset(x: playbackStore.isPlaying ? 0 : 1)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(MeMeetTheme.accentBlue))
            }
            .buttonStyle(.plain)
            .help(
                playbackStore.isPlaying
                    ? L10n.tr("Pause recording", ru: "Пауза", language: language)
                    : L10n.tr("Play recording", ru: "Воспроизвести запись", language: language)
            )

            Text(LLMService.formatTimestamp(displayedTime))
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(MeMeetTheme.textPrimary)
                .frame(minWidth: 38, alignment: .trailing)

            Slider(value: sliderBinding, in: 0...maxDuration, onEditingChanged: { editing in
                isScrubbing = editing
                if editing {
                    scrubTime = playbackStore.currentTime
                } else {
                    playbackStore.seek(to: scrubTime)
                }
            })
            .controlSize(.small)
            .tint(MeMeetTheme.accentBlue)

            Text(LLMService.formatTimestamp(playbackStore.duration))
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(MeMeetTheme.textSecondary)
                .frame(minWidth: 38, alignment: .leading)

            Button {
                playbackStore.setRate(nextSpeedRate(from: playbackStore.playbackRate))
            } label: {
                Text(speedLabel)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(playbackStore.playbackRate > 1.05 ? MeMeetTheme.accentBlue : MeMeetTheme.textSecondary)
                    .frame(minWidth: 34)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(playbackStore.playbackRate > 1.05 ? MeMeetTheme.accentBlue.opacity(0.15) : Color.white.opacity(0.06))
                            .overlay(
                                Capsule()
                                    .stroke(
                                        playbackStore.playbackRate > 1.05 ? MeMeetTheme.accentBlue.opacity(0.4) : MeMeetTheme.border,
                                        lineWidth: 0.8
                                    )
                            )
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L10n.tr("Playback speed (1× / 1.5× / 2×)", ru: "Скорость воспроизведения (1× / 1.5× / 2×)", language: language))

            if let err = playbackStore.errorMessage, !err.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(MeMeetTheme.warningAmber)
                    .help(err)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MeMeetTheme.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            playbackStore.isPlaying ? MeMeetTheme.accentBlue.opacity(0.38) : MeMeetTheme.border,
                            lineWidth: 1
                        )
                )
        )
    }
}

// MARK: - Clickable Transcript Segment Timestamp Badge

private struct SegmentTimestampBadge: View {
    let startSec: Double
    let audioAvailable: Bool
    let isActive: Bool
    let isPlaying: Bool
    let language: AppLanguage
    let onSeekAndPlay: () -> Void

    @State private var isHovering: Bool = false

    var body: some View {
        let formatted = LLMService.formatTimestamp(startSec)
        if audioAvailable {
            Button(action: onSeekAndPlay) {
                HStack(spacing: 4) {
                    Image(systemName: isActive && isPlaying ? "waveform" : (isHovering || isActive ? "play.circle.fill" : "play.circle"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isActive || isHovering ? MeMeetTheme.accentBlue : MeMeetTheme.textMuted)
                    Text(formatted)
                        .font(.system(size: 11, weight: isActive ? .semibold : .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isActive ? MeMeetTheme.accentBlue : (isHovering ? MeMeetTheme.textPrimary : MeMeetTheme.textMuted))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(
                            isActive
                                ? MeMeetTheme.accentBlue.opacity(0.18)
                                : (isHovering ? Color.white.opacity(0.08) : Color.white.opacity(0.035))
                        )
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHovering = hovering
            }
            .help(L10n.tr("Play from \(formatted)", ru: "Воспроизвести с \(formatted)", language: language))
        } else {
            Text(formatted)
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(MeMeetTheme.textMuted)
        }
    }
}
