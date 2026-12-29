import SwiftUI
import AppKit
import MeMeetCore

@MainActor
enum SnapshotRenderer {
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--snapshot"), idx + 1 < args.count else {
            return false
        }
        let outDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        // Always render release screenshots in English regardless of local UserDefaults
        L10n.language = .english
        let state = AppState(previewMode: true)
        state.appLanguage = .english
        state.showGlobalMeetingsChat = false
        state.systemAudioFilterEnabled = false
        state.visionFallbackEnabled = false
        state.globalChatStore.populatePreviewData()
        state.modelAndUpdateStore.populatePreviewData()
        state.learningBackupStore.populatePreviewData()
        state.playbackStore.populatePreviewData(meetingId: 1, currentTime: 14.5, duration: 1_480.0, isPlaying: false)

        // 1. Main 3-column window (Dictations)
        state.selectedSection = .dictations
        let dictationsView = MainWindowView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 1120, height: 700)
        renderToPNG(
            view: dictationsView,
            size: NSSize(width: 1120, height: 700),
            to: outDir.appendingPathComponent("memeet-dictations.png")
        )

        // 2. Meetings workspace (Formatted Summary + Transcript timeline views)
        state.selectedSection = .meetings
        state.meetings[0].summaryMarkdown = """
        Tested dual-channel meeting recording via Core Audio Process Tap and on-device speaker diarization with CoreML WeSpeaker. All utterances separated cleanly between Me, Alex, and Speaker 2.

        ## Key Decisions
        - Use native **Core Audio Process Tap** without installing BlackHole.
        - Store voice profiles in local SQLite for automatic speaker recognition on future calls.

        ## Action Items
        - [ ] **Me:** Rename "Speaker 2" to "Sam" and click "Remember voice".
        - [ ] **Alex:** Verify recognition quality in a noisy room with AirPods.

        ## Details & Context
        - Average `tinyasr` INT4 latency on Apple Silicon stays under `40 ms`.
        """
        let summaryView = MainWindowView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 1120, height: 700)
        renderToPNG(
            view: summaryView,
            size: NSSize(width: 1120, height: 700),
            to: outDir.appendingPathComponent("memeet-summary.png")
        )

        // 2b. Meeting Chat tab (populated English Q&A + pinned unclipped composer)
        state.llmConfig.meetingSummaryMode = .cloudHybrid
        state.llmConfig.cloudBaseURL = "https://openrouter.ai/api/v1"
        state.llmConfig.cloudModel = "deepseek/deepseek-v4.1-flash"
        let chatView = MeetingDetailView(appState: state, forcedInitialTab: .chat)
            .preferredColorScheme(.dark)
            .frame(width: 680, height: 660)
            .background(MeMeetTheme.detailBg)
        renderToPNG(
            view: chatView,
            size: NSSize(width: 680, height: 660),
            to: outDir.appendingPathComponent("memeet-chat.png")
        )

        state.meetings[0].summaryMarkdown = ""
        let meetingsView = MainWindowView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 1120, height: 700)
        renderToPNG(
            view: meetingsView,
            size: NSSize(width: 1120, height: 700),
            to: outDir.appendingPathComponent("memeet-transcript.png")
        )

        // 3. Standalone floating Settings window (General with App Language picker + AI)
        state.selectedSettingsTab = .general
        let settingsView = SettingsView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 820, height: 580)
        renderToPNG(
            view: settingsView,
            size: NSSize(width: 820, height: 580),
            to: outDir.appendingPathComponent("memeet-settings.png")
        )
        state.selectedSettingsTab = .ai
        state.llmConfig.meetingSummaryMode = .cloudHybrid
        state.llmConfig.cloudBaseURL = "https://openrouter.ai/api/v1"
        state.llmConfig.cloudModel = "deepseek/deepseek-v4.1-flash"
        let settingsAIView = SettingsView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 820, height: 580)
        renderToPNG(
            view: settingsAIView,
            size: NSSize(width: 820, height: 580),
            to: outDir.appendingPathComponent("memeet-settings-ai.png")
        )
        state.selectedSettingsTab = .general
        state.selectedSection = .dictionary
        let dictView = MainWindowView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 1120, height: 700)
        renderToPNG(
            view: dictView,
            size: NSSize(width: 1120, height: 700),
            to: outDir.appendingPathComponent("memeet-dictionary.png")
        )
        state.selectedSection = .dictations

        // 4. Floating HUD pill in active recording state (with live caption + green waveform)
        state.dictationPhase = .recording
        state.waveformBars = [0.35, 0.72, 0.94, 0.58, 0.66, 0.85, 0.98, 0.74, 0.38]
        state.liveCommittedText = "Look, I'm testing TinyASR and"
        state.livePartialText = "live auto-learning in MeMeet..."
        let hudView = ZStack {
            Color(hex: 0x0E0F18)
            FloatingHUDView(appState: state)
                .padding(.bottom, 12)
        }
        .preferredColorScheme(.dark)
        .frame(width: 440, height: 126)
        renderToPNG(
            view: hudView,
            size: NSSize(width: 440, height: 126),
            to: outDir.appendingPathComponent("memeet-hud.png")
        )

        // 5. Learned replacement HUD pill preview (gray old -> green new)
        state.dictationPhase = .idle
        state.hudToast = .learned(
            pairs: [AppState.LearnedPairDisplay(wrong: "hatkeys", right: "hotkeys")],
            terms: ["hotkeys"]
        )
        let learnedHudView = ZStack(alignment: .bottom) {
            Color(hex: 0x0E0F18)
            FloatingHUDView(appState: state)
                .padding(.bottom, 22)
        }
        .preferredColorScheme(.dark)
        .frame(width: 360, height: 84)
        renderToPNG(
            view: learnedHudView,
            size: NSSize(width: 360, height: 84),
            to: outDir.appendingPathComponent("memeet-learned-hud.png")
        )
        state.hudToast = nil

        // 6. Floating Meeting Overlay (expanded upward live transcript + control pill)
        state.isMeetingRecording = true
        state.systemAudioActive = true
        state.activeRecordingMeetingId = 1
        state.meetingElapsedSeconds = 252
        state.liveMeetingMeLevel = 0.72
        state.liveMeetingRemoteLevel = 0.45
        state.liveRecordingSegments = state.activeMeetingSegments
        state.liveMeetingRemotePartial = "Yeah, and it's super handy that the drawer opens upward right above the bar..."
        state.meetingOverlayMode = .expanded
        let overlayView = ZStack {
            Color(hex: 0x0E0F18)
            MeetingOverlayRootView(appState: state)
        }
        .preferredColorScheme(.dark)
        .frame(width: 420, height: 440)
        renderToPNG(
            view: overlayView,
            size: NSSize(width: 420, height: 440),
            to: outDir.appendingPathComponent("memeet-meeting-overlay.png")
        )
        state.isMeetingRecording = false
        state.activeRecordingMeetingId = nil
        state.liveMeetingRemotePartial = ""

        // 7. v0.4.0 — Meeting Transcript with active inline .m4a audio playback & highlighted segment
        let savedSummary = state.meetings[0].summaryMarkdown
        let savedAudioPath = state.meetings[0].audioPath
        let savedSegments = state.activeMeetingSegments
        let savedBanner = state.lastLearningBanner

        state.selectedSection = .meetings
        state.showGlobalMeetingsChat = false
        state.selectedMeetingId = state.meetings[0].id
        state.meetings[0].summaryMarkdown = ""
        state.meetings[0].audioPath = "/preview/meeting_1.m4a"
        state.lastLearningBanner = nil
        state.activeMeetingSegments = [
            MeetingSegment(
                id: 1,
                meetingId: 1,
                channel: .me,
                speakerClusterId: "me",
                speakerLabel: "Me",
                startSec: 24.0,
                endSec: 36.8,
                rawText: "Hey! Let's test dual-channel .m4a recording and speaker diarization in MeMeet."
            ),
            MeetingSegment(
                id: 2,
                meetingId: 1,
                channel: .remote,
                speakerClusterId: "profile_1",
                speakerProfileId: 1,
                speakerLabel: "Alex",
                startSec: 38.0,
                endSec: 47.5,
                rawText: "Sounds crystal clear! Clicking any transcript line jumps straight to that moment in the recording."
            ),
            MeetingSegment(
                id: 3,
                meetingId: 1,
                channel: .remote,
                speakerClusterId: "spk_2",
                speakerLabel: "Speaker 2",
                startSec: 48.4,
                endSec: 58.2,
                rawText: "And if we switch models later, offline re-transcribe rebuilds both the transcript and speaker clusters."
            ),
            MeetingSegment(
                id: 4,
                meetingId: 1,
                channel: .me,
                speakerClusterId: "me",
                speakerLabel: "Me",
                startSec: 59.0,
                endSec: 68.5,
                rawText: "Yep, everything stayed cleanly separated! I'll rename Speaker 2 to Sam and save the voice profile."
            )
        ]
        state.playbackStore.populatePreviewData(
            meetingId: state.meetings[0].id,
            currentTime: 42.5,
            duration: 252,
            isPlaying: true
        )
        let playbackView = MainWindowView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 1120, height: 700)
        renderToPNG(
            view: playbackView,
            size: NSSize(width: 1120, height: 700),
            to: outDir.appendingPathComponent("memeet-meeting-playback.png")
        )
        state.meetings[0].summaryMarkdown = savedSummary
        state.meetings[0].audioPath = savedAudioPath
        state.activeMeetingSegments = savedSegments
        state.lastLearningBanner = savedBanner
        state.playbackStore.populatePreviewData(
            meetingId: state.meetings[0].id,
            currentTime: 14.5,
            duration: 1_480.0,
            isPlaying: false
        )

        // 8. v0.4.0 — Ask All Meetings (Global cross-meeting chat with clickable citations)
        state.selectedSection = .meetings
        state.llmConfig.meetingSummaryMode = .cloudHybrid
        state.globalChatStore.populatePreviewData()
        state.showGlobalMeetingsChat = true
        let globalChatView = MainWindowView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 1120, height: 700)
        renderToPNG(
            view: globalChatView,
            size: NSSize(width: 1120, height: 700),
            to: outDir.appendingPathComponent("memeet-global-chat.png")
        )
        state.showGlobalMeetingsChat = false

        // 9. v0.4.0 — Settings -> General (Mic picker, Save Audio, Per-App Filter, Earcons, Launch at Login & Updates)
        state.selectedSettingsTab = .general
        state.availableInputDevices = [
            AudioInputDevice(id: 1, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isDefault: true),
            AudioInputDevice(id: 2, uid: "AirPodsProInput", name: "AirPods Pro", isDefault: false)
        ]
        state.selectedMicUID = "BuiltInMicrophoneDevice"
        state.saveMeetingAudioEnabled = true
        state.runningAppsForAudioFilter = [
            RunningAudioApp(pid: 101, bundleId: "us.zoom.xos", name: "Zoom", isLikelyMeetingApp: true),
            RunningAudioApp(pid: 102, bundleId: "com.google.Chrome", name: "Google Chrome", isLikelyMeetingApp: true),
            RunningAudioApp(pid: 103, bundleId: "com.tinyspeck.slackmacgap", name: "Slack", isLikelyMeetingApp: true)
        ]
        state.systemAudioFilterEnabled = true
        state.systemAudioTargetBundleIds = ["us.zoom.xos", "com.google.Chrome"]
        state.earconsEnabled = true
        state.earconVolume = 0.42
        state.modelAndUpdateStore.populatePreviewData()
        let settingsAudioEarconsView = SettingsView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 820, height: 1020)
        renderToPNG(
            view: settingsAudioEarconsView,
            size: NSSize(width: 820, height: 1020),
            to: outDir.appendingPathComponent("memeet-settings-audio-earcons.png")
        )
        state.selectedMicUID = ""
        state.systemAudioFilterEnabled = false
        state.systemAudioTargetBundleIds = []
        state.earconVolume = EarconEngine.defaultVolume

        // 9b. v0.4.0 — Settings -> Permissions (with optional Screen Recording for Vision Fallback)
        state.selectedSettingsTab = .permissions
        state.hasMicPermission = true
        state.hasAccessibilityPermission = true
        state.systemAudioActive = true
        state.screenRecordingGranted = true
        let settingsPermView = SettingsView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 820, height: 560)
        renderToPNG(
            view: settingsPermView,
            size: NSSize(width: 820, height: 560),
            to: outDir.appendingPathComponent("memeet-settings-permissions.png")
        )

        // 9c. v0.4.0 — Spotlight-style Floating Search Popup (SQLite FTS5)
        state.selectedSection = .meetings
        state.searchQuery = "TinyASR"
        state.ftsSearchHits = [
            FTSSearchHit(kind: .meeting, recordId: 1, parentMeetingId: 1, title: "Product Sync · TinyASR", snippet: "Tested dual-channel .m4a recording and «TinyASR» INT4 latency under 40ms", rank: -3.2),
            FTSSearchHit(kind: .segment, recordId: 2, parentMeetingId: 1, title: "Product Sync · TinyASR", snippet: "Alex: Sounds crystal clear! «TinyASR» context biasing catches every term live.", rank: -2.5),
            FTSSearchHit(kind: .dictation, recordId: 1, parentMeetingId: nil, title: "Cursor · Dictation", snippet: "Let's test «TinyASR» context biasing and automatic edit learning in MeMeet", rank: -1.9)
        ]
        state.isSearchPopupPresented = true
        let ftsSearchView = MainWindowView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 1120, height: 700)
        renderToPNG(
            view: ftsSearchView,
            size: NSSize(width: 1120, height: 700),
            to: outDir.appendingPathComponent("memeet-fts-search.png")
        )
        state.isSearchPopupPresented = false
        state.searchQuery = ""
        state.ftsSearchHits = []

        // 10. v0.4.0 — Settings -> AI & Models (ASR Backend, Model Manager catalog & opt-in Vision Fallback)
        state.selectedSettingsTab = .ai
        state.llmConfig.meetingSummaryMode = .cloudHybrid
        state.llmConfig.cloudBaseURL = "https://openrouter.ai/api/v1"
        state.llmConfig.cloudModel = "deepseek/deepseek-v4.1-flash"
        state.modelAndUpdateStore.populatePreviewData()
        state.visionFallbackEnabled = true
        state.screenRecordingGranted = true
        let settingsModelsVisionView = SettingsView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 820, height: 720)
        renderToPNG(
            view: settingsModelsVisionView,
            size: NSSize(width: 820, height: 720),
            to: outDir.appendingPathComponent("memeet-settings-models-vision.png")
        )
        state.visionFallbackEnabled = false
        state.selectedSettingsTab = .general

        // 11. v0.4.0 — Dictionary Analytics, JSON Knowledge Backup & Learning Clips
        state.selectedSection = .dictionary
        state.learningBackupStore.populatePreviewData()
        state.learningBackupStore.saveLearningClipsEnabled = true
        let dictionaryAnalyticsView = MainWindowView(appState: state)
            .preferredColorScheme(.dark)
            .frame(width: 1120, height: 700)
        renderToPNG(
            view: dictionaryAnalyticsView,
            size: NSSize(width: 1120, height: 700),
            to: outDir.appendingPathComponent("memeet-dictionary-analytics.png")
        )
        state.learningBackupStore.saveLearningClipsEnabled = false
        state.selectedSection = .dictations

        // 12. v0.4.0 — First-Launch Onboarding Wizard (Permissions & Welcome steps)
        let onboardingPermissionsView = OnboardingView(appState: state, initialStep: 1)
            .preferredColorScheme(.dark)
            .frame(width: 620, height: 500)
            .background(MeMeetTheme.detailBg)
        renderToPNG(
            view: onboardingPermissionsView,
            size: NSSize(width: 620, height: 500),
            to: outDir.appendingPathComponent("memeet-onboarding.png")
        )

        let onboardingWelcomeView = OnboardingView(appState: state, initialStep: 0)
            .preferredColorScheme(.dark)
            .frame(width: 620, height: 500)
            .background(MeMeetTheme.detailBg)
        renderToPNG(
            view: onboardingWelcomeView,
            size: NSSize(width: 620, height: 500),
            to: outDir.appendingPathComponent("memeet-onboarding-welcome.png")
        )

        return true
    }

    private static func renderToPNG<V: View>(view: V, size: NSSize, to url: URL) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 0.09, green: 0.09, blue: 0.10, alpha: 1.0)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        // Allow SwiftUI layout pass to settle
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
        window.orderOut(nil)
    }
}
