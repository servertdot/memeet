import SwiftUI
import AppKit
import MeMeetCore

enum MeetingOverlayMode: Equatable {
    case minimized
    case pill
    case expanded
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Manages the always-on-top floating Meeting Overlay panel.
/// Anchored at bottom-right (draggable anywhere), dynamically resizing its window frame
/// anchored to bottom-right so it grows UPWARD when expanded and never blocks clicks
/// on underlying windows when collapsed to pill or minimized button.
@MainActor
final class MeetingOverlayController {
    private var panel: OverlayPanel?
    private weak var appState: AppState?
    private var hasCustomPosition = false
    private var isProgrammaticFrameChange = false

    static func panelSize(for mode: MeetingOverlayMode) -> CGSize {
        switch mode {
        case .minimized: return CGSize(width: 96, height: 52)
        case .pill:      return CGSize(width: 372, height: 56)
        case .expanded:  return CGSize(width: 388, height: 416)
        }
    }

    func attach(appState: AppState) {
        self.appState = appState
    }

    func show() {
        ensurePanel()
        let mode = appState?.meetingOverlayMode ?? .pill
        if !hasCustomPosition {
            positionBottomRight(for: mode)
        } else {
            updateSize(for: mode, animated: false)
        }
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func updateSize(for mode: MeetingOverlayMode, animated: Bool = true) {
        guard let panel else { return }
        let targetSize = Self.panelSize(for: mode)
        let current = panel.frame
        guard abs(current.width - targetSize.width) > 0.5 || abs(current.height - targetSize.height) > 0.5 else {
            return
        }

        // Keep horizontal center & bottom edge anchored so the drawer opens dead-center directly above the pill
        var newX = current.midX - targetSize.width / 2
        var newY = current.minY

        if let visible = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            newX = max(visible.minX + 12, min(newX, visible.maxX - targetSize.width - 12))
            newY = max(visible.minY + 12, min(newY, visible.maxY - targetSize.height - 12))
        }

        let targetFrame = NSRect(x: newX, y: newY, width: targetSize.width, height: targetSize.height)
        isProgrammaticFrameChange = true
        panel.setFrame(targetFrame, display: true, animate: animated)
        isProgrammaticFrameChange = false
    }

    private func ensurePanel() {
        guard panel == nil, let appState else { return }
        let initialSize = Self.panelSize(for: appState.meetingOverlayMode)
        let hosting = NSHostingView(rootView: MeetingOverlayRootView(appState: appState))
        hosting.frame = NSRect(origin: .zero, size: initialSize)

        let p = OverlayPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.becomesKeyOnlyIfNeeded = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.contentView = hosting

        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: p, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isProgrammaticFrameChange else { return }
                self.hasCustomPosition = true
            }
        }
        self.panel = p
    }

    private func positionBottomRight(for mode: MeetingOverlayMode) {
        guard let panel else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let size = Self.panelSize(for: mode)
        // Center horizontally over the right-side expanded footprint so expanding never shifts sideways
        let expandedWidth = Self.panelSize(for: .expanded).width
        let anchorCenterX = visible.maxX - expandedWidth / 2 - 18
        let x = anchorCenterX - size.width / 2
        let y = visible.minY + 18
        isProgrammaticFrameChange = true
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        isProgrammaticFrameChange = false
    }
}

struct MeetingOverlayRootView: View {
    enum OverlayTab: String, CaseIterable {
        case transcript = "Transcript"
        case notes = "Notes"

        func title(for language: AppLanguage) -> String {
            switch self {
            case .transcript: return L10n.tr("Transcript", ru: "Транскрипт", language: language)
            case .notes: return L10n.tr("Notes", ru: "Заметки", language: language)
            }
        }
    }

    @ObservedObject var appState: AppState
    @State private var activeTab: OverlayTab = .transcript
    @State private var liveNotesDraft: String = ""

    var body: some View {
        VStack(alignment: .center, spacing: 8) {
            Spacer(minLength: 0)

            if appState.isMeetingRecording {
                // Upward-expanding Live Transcript & Notes Drawer
                if appState.meetingOverlayMode == .expanded {
                    expandedDrawer
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Bottom anchored bar (either single mini button or compact control pill)
                if appState.meetingOverlayMode == .minimized {
                    minimizedButton
                        .transition(.scale(scale: 0.88).combined(with: .opacity))
                } else {
                    controlPill
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.spring(response: 0.24, dampingFraction: 0.88), value: appState.meetingOverlayMode)
        .onAppear { syncNotes() }
        .onChange(of: appState.activeRecordingMeetingId) { _, _ in syncNotes() }
    }

    private func syncNotes() {
        if let active = appState.activeRecordingMeeting {
            liveNotesDraft = active.contextHint
        }
    }

    // MARK: - State 1: Single Minimized Expandable Button

    private var minimizedButton: some View {
        Button {
            appState.meetingOverlayMode = .pill
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.isMeetingPaused ? MeMeetTheme.warningAmber : MeMeetTheme.recordRed)
                    .frame(width: 7, height: 7)
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Image(systemName: "chevron.up")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(MeMeetTheme.textMuted)
            }
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(Capsule().fill(Color(hex: 0x1B1C1E, opacity: 0.96)))
            .overlay(
                Capsule().stroke(
                    (appState.isMeetingPaused ? MeMeetTheme.warningAmber : MeMeetTheme.recordRed).opacity(0.42),
                    lineWidth: 1
                )
            )
            .compositingGroup()
            .shadow(color: .black.opacity(0.5), radius: 14, y: 5)
        }
        .buttonStyle(.plain)
        .help(appState.tr("Expand meeting recording bar", ru: "Развернуть панель записи созвона"))
    }

    // MARK: - State 2: Compact Control Pill

    private var controlPill: some View {
        let isExpanded = appState.meetingOverlayMode == .expanded

        return HStack(spacing: 6) {
            // REC / PAUSED status dot + elapsed timer
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.isMeetingPaused ? MeMeetTheme.warningAmber : MeMeetTheme.recordRed)
                    .frame(width: 7, height: 7)
                Text(LLMService.formatTimestamp(Double(appState.meetingElapsedSeconds)))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(appState.isMeetingPaused ? MeMeetTheme.warningAmber : MeMeetTheme.textPrimary)
                    .lineLimit(1)
            }
            .padding(.leading, 4)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1, height: 14)

            // Interactive audio source mute toggles with integrated live level bars
            HStack(spacing: 5) {
                OverlayAudioMuteButton(
                    activeIcon: "mic.fill",
                    mutedIcon: "mic.slash.fill",
                    isMuted: appState.isMeetingMicMuted,
                    isUnavailable: false,
                    isPaused: appState.isMeetingPaused,
                    level: appState.liveMeetingMeLevel,
                    activeColor: MeMeetTheme.recordGreen,
                    tooltip: appState.isMeetingMicMuted
                        ? appState.tr("Unmute microphone in MeMeet", ru: "Включить микрофон для MeMeet")
                        : appState.tr("Mute microphone in MeMeet", ru: "Выключить микрофон для MeMeet")
                ) {
                    appState.toggleMeetingMicMute()
                }

                OverlayAudioMuteButton(
                    activeIcon: "speaker.wave.2.fill",
                    mutedIcon: "speaker.slash.fill",
                    isMuted: appState.isMeetingSystemAudioMuted,
                    isUnavailable: !appState.systemAudioActive,
                    isPaused: appState.isMeetingPaused,
                    level: appState.liveMeetingRemoteLevel,
                    activeColor: MeMeetTheme.accentBlue,
                    tooltip: systemAudioMuteTooltip
                ) {
                    appState.toggleMeetingSystemAudioMute()
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1, height: 14)

            // Expand / Collapse upward Live Transcript drawer
            Button {
                appState.meetingOverlayMode = isExpanded ? .pill : .expanded
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isExpanded ? "chevron.down" : "text.bubble")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !isExpanded {
                        Text("Live")
                            .font(.system(size: 11, weight: .semibold))
                    }
                }
                .foregroundStyle(isExpanded ? MeMeetTheme.textPrimary : MeMeetTheme.accentBlue)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(
                    Capsule().fill(isExpanded ? Color.white.opacity(0.08) : MeMeetTheme.accentBlue.opacity(0.16))
                )
            }
            .buttonStyle(OverlayPressButtonStyle())
            .help(isExpanded
                ? appState.tr("Hide live transcript", ru: "Скрыть живой транскрипт")
                : appState.tr("Open live transcript", ru: "Открыть живой транскрипт вверх"))

            // Pause / Resume
            Button {
                appState.toggleMeetingPause()
            } label: {
                Image(systemName: appState.isMeetingPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(appState.isMeetingPaused ? MeMeetTheme.recordGreen : MeMeetTheme.textPrimary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(OverlayPressButtonStyle())
            .help(appState.isMeetingPaused
                ? appState.tr("Resume recording", ru: "Продолжить запись")
                : appState.tr("Pause", ru: "Пауза"))

            // Stop meeting completely
            Button {
                appState.stopMeeting()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(MeMeetTheme.recordRed))
            }
            .buttonStyle(OverlayPressButtonStyle())
            .help(appState.tr("Stop meeting recording", ru: "Остановить запись созвона"))

            // Collapse down to single mini button
            Button {
                appState.meetingOverlayMode = .minimized
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(OverlayPressButtonStyle())
            .help(appState.tr("Minimize to compact button", ru: "Свернуть в мини-кнопку"))
        }
        .padding(.horizontal, 8)
        .frame(height: 36)
        .background(Capsule().fill(Color(hex: 0x1B1C1E, opacity: 0.96)))
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
        .compositingGroup()
        .shadow(color: .black.opacity(0.55), radius: 16, y: 6)
    }

    private var systemAudioMuteTooltip: String {
        if appState.isMeetingSystemAudioMuted {
            return appState.tr("Unmute system audio in MeMeet", ru: "Включить звук динамиков для MeMeet")
        }
        if !appState.systemAudioActive {
            return appState.tr(
                "System audio unavailable (click to mute capture)",
                ru: "Системный звук недоступен (нажмите, чтобы заглушить захват)"
            )
        }
        return appState.tr("Mute system audio in MeMeet", ru: "Выключить звук динамиков для MeMeet")
    }

    // MARK: - State 3: Upward-Opening Live Transcript & Notes Drawer

    private var expandedDrawer: some View {
        VStack(spacing: 0) {
            // Drawer Header
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(OverlayTab.allCases, id: \.self) { tab in
                        let active = activeTab == tab
                        Button {
                            activeTab = tab
                        } label: {
                            Text(tab.title(for: appState.appLanguage))
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? MeMeetTheme.textPrimary : MeMeetTheme.textMuted)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(active ? Color.white.opacity(0.09) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                if appState.isMeetingPaused {
                    Text(appState.tr("PAUSED", ru: "ПАУЗА"))
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(MeMeetTheme.warningAmber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(MeMeetTheme.warningBg))
                }

                Button {
                    appState.selectedSection = .meetings
                    if let id = appState.activeRecordingMeetingId {
                        appState.selectMeeting(id: id)
                    }
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(appState.tr("Open in MeMeet window", ru: "Открыть в окне MeMeet"))

                Button {
                    appState.meetingOverlayMode = .pill
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(appState.tr("Collapse transcript drawer", ru: "Свернуть окно транскрипта"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Rectangle().fill(MeMeetTheme.border).frame(height: 1)

            // Drawer Content
            switch activeTab {
            case .transcript:
                overlayTranscriptFeed
            case .notes:
                overlayNotesView
            }
        }
        .frame(width: 372, height: 344)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(hex: 0x17181A, opacity: 0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.13), lineWidth: 1)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.6), radius: 20, y: 8)
    }

    private var overlayTranscriptFeed: some View {
        let segments = appState.liveRecordingSegments
        let hasLivePartials = !appState.liveMeetingMePartial.isEmpty || !appState.liveMeetingRemotePartial.isEmpty

        return ScrollViewReader { proxy in
            ScrollView {
                if segments.isEmpty && !hasLivePartials {
                    let bothMuted = appState.isMeetingMicMuted && appState.isMeetingSystemAudioMuted
                    VStack(spacing: 8) {
                        Image(systemName: bothMuted ? "speaker.slash" : "waveform")
                            .font(.system(size: 22))
                            .foregroundStyle(bothMuted ? MeMeetTheme.recordRed.opacity(0.85) : MeMeetTheme.textMuted)
                        Text(appState.isMeetingPaused
                            ? appState.tr("Recording paused", ru: "Запись на паузе")
                            : (bothMuted
                                ? appState.tr("Mic & speakers muted", ru: "Микрофон и звук выключены")
                                : appState.tr("Listening to conversation…", ru: "Слушаю разговор…")))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(MeMeetTheme.textSecondary)
                        Text(bothMuted && !appState.isMeetingPaused
                            ? appState.tr(
                                "Unmute your mic or system audio below to capture speech.",
                                ru: "Включите микрофон или системный звук на панели ниже, чтобы продолжить запись."
                            )
                            : appState.tr(
                                "Turns from \"Me\" and remote speakers will appear here in real time.",
                                ru: "Реплики «Я» и собеседников появятся здесь в реальном времени."
                            ))
                            .font(.system(size: 11))
                            .foregroundStyle(MeMeetTheme.textMuted)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 260)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 92)
                } else {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(segments) { seg in
                            overlaySegmentRow(seg)
                                .id(seg.id)
                        }

                        if !appState.liveMeetingMePartial.isEmpty {
                            overlayPartialRow(channel: .me, text: appState.liveMeetingMePartial)
                                .id("partial_me")
                        }
                        if !appState.liveMeetingRemotePartial.isEmpty {
                            overlayPartialRow(channel: .remote, text: appState.liveMeetingRemotePartial)
                                .id("partial_remote")
                        }

                        Color.clear
                            .frame(height: 2)
                            .id("bottom_anchor")
                    }
                    .padding(12)
                }
            }
            .onChange(of: segments.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo("bottom_anchor", anchor: .bottom)
                }
            }
            .onChange(of: appState.liveMeetingMePartial) { _, _ in
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
            .onChange(of: appState.liveMeetingRemotePartial) { _, _ in
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
        }
    }

    private func overlaySegmentRow(_ segment: MeetingSegment) -> some View {
        let barColor = MeMeetTheme.speakerColor(clusterId: segment.speakerClusterId, channel: segment.channel)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(LLMService.formatTimestamp(segment.startSec))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MeMeetTheme.textMuted)
                Text("·")
                    .font(.system(size: 10))
                    .foregroundStyle(MeMeetTheme.textMuted)
                Text(segment.speakerLabel)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(barColor.opacity(0.95))
                if segment.speakerProfileId != nil {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(barColor)
                }
            }
            HStack(alignment: .top, spacing: 8) {
                Capsule()
                    .fill(barColor.opacity(0.88))
                    .frame(width: 2)
                    .padding(.vertical, 2)
                Text(segment.displayText)
                    .font(.system(size: 12))
                    .lineSpacing(2)
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func overlayPartialRow(channel: MeetingChannel, text: String) -> some View {
        let barColor = channel == .me ? MeMeetTheme.recordGreen : MeMeetTheme.accentBlue
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle().fill(barColor).frame(width: 5, height: 5)
                Text("\(channel.defaultSpeakerLabel)…")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(barColor.opacity(0.85))
            }
            HStack(alignment: .top, spacing: 8) {
                Capsule()
                    .fill(barColor.opacity(0.42))
                    .frame(width: 2)
                    .padding(.vertical, 2)
                Text(text)
                    .font(.system(size: 12))
                    .lineSpacing(2)
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var overlayNotesView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(appState.tr("Meeting notes & context", ru: "Заметки и контекст созвона"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textMuted)
            TextEditor(text: $liveNotesDraft)
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textPrimary)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.white.opacity(0.04))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(MeMeetTheme.border))
                )
                .onChange(of: liveNotesDraft) { _, newValue in
                    if let id = appState.activeRecordingMeetingId {
                        appState.updateMeetingMeta(id: id, contextHint: newValue)
                    }
                }
        }
        .padding(12)
    }
}

private struct OverlayPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct OverlayAudioMuteButton: View {
    let activeIcon: String
    let mutedIcon: String
    let isMuted: Bool
    let isUnavailable: Bool
    let isPaused: Bool
    let level: Float
    let activeColor: Color
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    private var backgroundFill: Color {
        if isMuted {
            return MeMeetTheme.recordRed.opacity(isHovered ? 0.28 : 0.20)
        }
        if isUnavailable {
            return MeMeetTheme.warningAmber.opacity(isHovered ? 0.22 : 0.15)
        }
        return Color.white.opacity(isHovered ? 0.12 : 0.07)
    }

    private var strokeColor: Color {
        if isMuted {
            return MeMeetTheme.recordRed.opacity(0.48)
        }
        if isUnavailable {
            return MeMeetTheme.warningAmber.opacity(0.38)
        }
        return Color.white.opacity(isHovered ? 0.16 : 0.08)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isMuted {
                    Image(systemName: mutedIcon)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.recordRed)
                } else if isUnavailable {
                    Image(systemName: mutedIcon)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.warningAmber)
                } else {
                    Image(systemName: activeIcon)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isPaused ? MeMeetTheme.textMuted : MeMeetTheme.textPrimary)
                    levelBar
                }
            }
            .frame(width: 34, height: 24)
            .background(Capsule().fill(backgroundFill))
            .overlay(Capsule().stroke(strokeColor, lineWidth: 0.85))
            .animation(.easeOut(duration: 0.15), value: isMuted)
            .animation(.easeOut(duration: 0.12), value: isHovered)
        }
        .buttonStyle(OverlayPressButtonStyle())
        .onHover { isHovered = $0 }
        .help(tooltip)
    }

    private var levelBar: some View {
        let clamped = CGFloat(min(1.0, max(0.0, level)))
        let h = isPaused ? 4 : max(4, 4 + clamped * 9)
        return Capsule()
            .fill(isPaused ? Color.white.opacity(0.22) : activeColor)
            .frame(width: 3, height: h)
            .animation(.easeOut(duration: 0.08), value: level)
    }
}
