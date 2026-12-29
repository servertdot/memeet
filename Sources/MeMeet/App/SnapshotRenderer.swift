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
