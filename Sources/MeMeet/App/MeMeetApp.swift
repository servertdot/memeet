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
            Image(systemName: (appState.dictationPhase == .recording || appState.isMeetingRecording) ? "waveform.circle.fill" : "waveform")
                .symbolRenderingMode(.hierarchical)
        }
    }
}

struct MenuBarContentView: View {
    @ObservedObject var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(appState.dictationPhase == .recording ? "Остановить диктовку" : "Начать диктовку (\(appState.primaryHotkeySummary))") {
            appState.toggleDictation()
        }
        .keyboardShortcut("d", modifiers: [.command, .shift])

        Button(appState.isMeetingRecording ? "Остановить запись созвона" : "Записать созвон (Я + Собеседник)") {
            appState.toggleMeetingRecording()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }

        if appState.isMeetingRecording {
            Button(appState.isMeetingPaused ? "Продолжить запись созвона" : "Пауза записи созвона") {
                appState.toggleMeetingPause()
            }

            Button(appState.showMeetingOverlay ? "Скрыть плавающий оверлей" : "Показать плавающий оверлей") {
                appState.showMeetingOverlay.toggle()
            }
        }

        Divider()

        Menu("Язык: \(appState.languageMode.displayName)") {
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

        Button("Открыть MeMeet") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }

        Button("Настройки…") {
            openWindow(id: "settings")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

        Text("Словарь: \(appState.dictionaryTerms.count) · Авто-замен: \(appState.correctionPairs.count)")
            .font(.caption)
            .foregroundStyle(.secondary)

        Divider()

        Button("Выйти из MeMeet") {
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
            Button("Settings…") {
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}
