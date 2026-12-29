import SwiftUI
import AppKit
import MeMeetCore

@main
struct MeMeetApp: App {
    @StateObject private var appState: AppState

    init() {
        if SnapshotRenderer.runIfRequested() {
            exit(0)
        }
        _appState = StateObject(wrappedValue: AppState())
    }

    var body: some Scene {
        Window("MeMeet", id: "main") {
            MainWindowView(appState: appState)
                .preferredColorScheme(.dark)
                .frame(minWidth: 920, minHeight: 600)
                .onAppear {
                    Self.applyApplicationIconIfNeeded()
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1120, height: 700)
        .commands {
            MeMeetCommands(appState: appState)
        }

        Window("Settings", id: "settings") {
            SettingsView(appState: appState)
                .preferredColorScheme(.dark)
                .frame(minWidth: 740, minHeight: 500)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 820, height: 580)

        MenuBarExtra {
            MenuBarContentView(appState: appState)
        } label: {
            Image(systemName: (appState.dictationPhase == .recording || appState.isMeetingRecording || appState.isLiveActionActive) ? "waveform.circle.fill" : "waveform")
                .symbolRenderingMode(.hierarchical)
        }
    }

    static func loadAppIconImage() -> NSImage? {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
            Bundle.main.resourceURL?
                .appendingPathComponent("MeMeet_MeMeet.bundle")
                .appendingPathComponent("AppIcon.icns"),
            Bundle.main.executableURL?
                .deletingLastPathComponent()
                .appendingPathComponent("MeMeet_MeMeet.bundle")
                .appendingPathComponent("AppIcon.icns")
        ]
        for url in candidates.compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: url.path),
               let image = NSImage(contentsOf: url) {
                return image
            }
        }
        return nil
    }

    static func applyApplicationIconIfNeeded() {
        // When launched as a packaged .app bundle, macOS loads CFBundleIconFile natively.
        // Setting applicationIconImage here ensures `swift run` dev launches also show MeMeet's icon.
        guard Bundle.main.bundleURL.pathExtension != "app",
              let image = loadAppIconImage() else {
            return
        }
        NSApp.applicationIconImage = image
    }
}

struct MenuBarContentView: View {
    @ObservedObject var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(
            appState.dictationPhase == .recording && appState.activeDictationIntent == .dictate
                ? appState.tr("Stop Dictation", ru: "Остановить диктовку")
                : appState.tr("Start Dictation (\(appState.primaryHotkeySummary))", ru: "Начать диктовку (\(appState.primaryHotkeySummary))")
        ) {
            appState.toggleDictation()
        }
        .keyboardShortcut("d", modifiers: [.command, .shift])

        Button(
            appState.dictationPhase == .recording && appState.activeDictationIntent == .voiceCommand
                ? appState.tr("Run Voice Command", ru: "Выполнить команду")
                : appState.tr("Voice Command (\(appState.voiceCommandHotkeySummary))", ru: "Голосовая команда (\(appState.voiceCommandHotkeySummary))")
        ) {
            appState.toggleVoiceCommand()
        }

        Button(
            appState.isLiveActionActive
                ? appState.tr("Stop Live Action Mode", ru: "Выключить Live-режим команд")
                : appState.tr("Live Action Mode (\(appState.liveActionHotkeySummary))", ru: "Live-режим команд (\(appState.liveActionHotkeySummary))")
        ) {
            appState.toggleLiveActionMode()
        }

        Button(
            appState.isMeetingRecording
                ? appState.tr("Stop Meeting Recording", ru: "Остановить запись созвона")
                : appState.tr("Record Meeting (Me + Speaker)", ru: "Записать созвон (Я + Собеседник)")
        ) {
            appState.toggleMeetingRecording()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }

        Button(appState.tr("Ask All Meetings", ru: "Спросить по всем созвонам")) {
            appState.selectedSection = .meetings
            appState.showGlobalMeetingsChat = true
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }

        if appState.isMeetingRecording {
            Button(
                appState.isMeetingPaused
                    ? appState.tr("Resume Meeting Recording", ru: "Продолжить запись созвона")
                    : appState.tr("Pause Meeting Recording", ru: "Пауза записи созвона")
            ) {
                appState.toggleMeetingPause()
            }

            Button(
                appState.isMeetingMicMuted
                    ? appState.tr("Unmute Mic in MeMeet", ru: "Включить микрофон в MeMeet")
                    : appState.tr("Mute Mic in MeMeet", ru: "Заглушить микрофон в MeMeet")
            ) {
                appState.toggleMeetingMicMute()
            }

            Button(
                appState.isMeetingSystemAudioMuted
                    ? appState.tr("Unmute System Audio in MeMeet", ru: "Включить звук динамиков в MeMeet")
                    : appState.tr("Mute System Audio in MeMeet", ru: "Заглушить звук динамиков в MeMeet")
            ) {
                appState.toggleMeetingSystemAudioMute()
            }

            Button(
                appState.showMeetingOverlay
                    ? appState.tr("Hide Floating Overlay", ru: "Скрыть плавающий оверлей")
                    : appState.tr("Show Floating Overlay", ru: "Показать плавающий оверлей")
            ) {
                appState.showMeetingOverlay.toggle()
            }
        }

        Divider()

        Menu(appState.tr("Speech Language: \(appState.languageMode.displayName)", ru: "Язык речи: \(appState.languageMode.displayName)")) {
            ForEach(LanguageMode.allCases) { mode in
                Button {
                    appState.languageMode = mode
                } label: {
                    if appState.languageMode == mode {
                        Label(mode.displayName, systemImage: "checkmark")
                    } else {
                        Text(mode.displayName)
                    }
                }
            }
        }

        Button(appState.tr("Open MeMeet", ru: "Открыть MeMeet")) {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }

        Button(appState.tr("Settings…", ru: "Настройки…")) {
            openWindow(id: "settings")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut(",", modifiers: .command)

        Button(appState.tr("Setup Guide…", ru: "Мастер настройки…")) {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
            appState.reopenOnboarding()
        }

        Button(appState.tr("Check for Updates…", ru: "Проверить обновления…")) {
            appState.modelAndUpdateStore.checkForUpdates(silentIfUpToDate: false)
            if appState.modelAndUpdateStore.availableRelease != nil {
                appState.modelAndUpdateStore.showUpdateSheet = true
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            } else {
                Task { @MainActor in
                    for _ in 0..<80 {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        if !appState.modelAndUpdateStore.isCheckingUpdates {
                            if appState.modelAndUpdateStore.availableRelease != nil {
                                openWindow(id: "main")
                                NSApp.activate(ignoringOtherApps: true)
                            }
                            break
                        }
                    }
                }
            }
        }

        Divider()

        Text(appState.tr(
            "Dictionary: \(appState.dictionaryTerms.count) · Corrections: \(appState.correctionPairs.count)",
            ru: "Словарь: \(appState.dictionaryTerms.count) · Авто-замен: \(appState.correctionPairs.count)"
        ))
            .font(.caption)
            .foregroundStyle(.secondary)

        Divider()

        Button(appState.tr("Quit MeMeet", ru: "Выйти из MeMeet")) {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

struct MeMeetCommands: Commands {
    @ObservedObject var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(appState.tr("Settings…", ru: "Настройки…")) {
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        CommandGroup(replacing: .sidebar) {
            Button(appState.tr("Toggle Sidebar", ru: "Показать / скрыть сайдбар")) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    appState.columnVisibility = (appState.columnVisibility == .detailOnly) ? .all : .detailOnly
                }
            }
            .keyboardShortcut("b", modifiers: .command)
        }

        CommandGroup(after: .textEditing) {
            Button(appState.tr("Quick Search…", ru: "Быстрый поиск…")) {
                if appState.isSearchPopupPresented {
                    appState.closeSearchPopup()
                } else {
                    appState.openSearchPopup()
                }
            }
            .keyboardShortcut("k", modifiers: .command)
        }
    }
}
