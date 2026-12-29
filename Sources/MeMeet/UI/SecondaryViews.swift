import SwiftUI
import MeMeetCore

// MARK: - Unified Smart Dictionary View (Terms + Auto-Replacements Grouped by Word)

struct DictionaryView: View {
    enum FilterMode: String, CaseIterable, Identifiable {
        case all
        case withReplacements
        case termsOnly

        var id: String { rawValue }
    }

    @ObservedObject var appState: AppState
    @State private var newRightPhrase: String = ""
    @State private var newWrongAlias: String = ""
    @State private var filter: FilterMode = .all
    @State private var addingAliasEntryId: String?
    @State private var inlineAliasDraft: String = ""

    private var allEntries: [AppState.UnifiedDictionaryEntry] {
        appState.unifiedDictionaryEntries
    }

    private var filteredEntries: [AppState.UnifiedDictionaryEntry] {
        let q = appState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allEntries.filter { entry in
            switch filter {
            case .all: break
            case .withReplacements: if !entry.hasCorrections { return false }
            case .termsOnly: if entry.hasCorrections { return false }
            }
            guard !q.isEmpty else { return true }
            if entry.phrase.lowercased().contains(q) { return true }
            if entry.term?.appBundleId?.lowercased().contains(q) == true { return true }
            return entry.corrections.contains { $0.wrongText.lowercased().contains(q) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(appState.tr("Dictionary", ru: "Словарь"))
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Text(appState.tr(
                    "Words MeMeet boosts during recognition and error patterns it automatically fixes. Learns from your edits automatically.",
                    ru: "Слова для подсказки tinyasr и правила авто-замен. Пополняется вручную и автоматически из ваших правок."
                ))
                .font(.system(size: 12.5))
                .foregroundStyle(MeMeetTheme.textSecondary)
            }

            // Unified Add Bar: Word + optional "Replace from" misheard alias
            HStack(spacing: 8) {
                TextField(
                    appState.tr("Word (e.g. Granola, TinyASR)", ru: "Слово (напр. Granola, TinyASR)"),
                    text: $newRightPhrase
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(MeMeetTheme.cardBg)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(MeMeetTheme.border))
                )
                .onSubmit(addEntry)

                Image(systemName: "arrow.left")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textMuted)

                TextField(
                    appState.tr("Replace from (optional, e.g. Гранула)", ru: "Заменять из (необязательно, напр. Гранула)"),
                    text: $newWrongAlias
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(MeMeetTheme.cardBg)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(MeMeetTheme.border))
                )
                .onSubmit(addEntry)

                Button(action: addEntry) {
                    Label(appState.tr("Add", ru: "Добавить"), systemImage: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(MeMeetTheme.accentBlue))
                }
                .buttonStyle(.plain)
                .disabled(newRightPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            // Lightweight filter bar
            if !allEntries.isEmpty {
                let withRepCount = allEntries.filter(\.hasCorrections).count
                let termsOnlyCount = allEntries.count - withRepCount
                HStack(spacing: 6) {
                    filterPill(.all, label: appState.tr("All", ru: "Все"), count: allEntries.count)
                    filterPill(.withReplacements, label: appState.tr("Auto-replace", ru: "С заменами"), count: withRepCount)
                    filterPill(.termsOnly, label: appState.tr("Terms only", ru: "Только термины"), count: termsOnlyCount)
                    Spacer()
                }
            }

            if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "character.book.closed")
                        .font(.system(size: 30))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(allEntries.isEmpty
                        ? appState.tr("Dictionary is empty", ru: "Словарь пока пуст")
                        : appState.tr("Nothing matches this filter", ru: "Ничего не найдено"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text(appState.tr(
                        "Add a word above or edit any dictation — MeMeet automatically learns terms and replacement rules.",
                        ru: "Добавьте слово сверху или исправьте любую диктовку — MeMeet сам запомнит термины и правила замен."
                    ))
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(filteredEntries) { entry in
                            entryRow(entry)
                        }
                    }
                }
            }
        }
        .padding(24)
    }

    private func filterPill(_ mode: FilterMode, label: String, count: Int) -> some View {
        let active = filter == mode
        return Button {
            filter = mode
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(active ? Color.white.opacity(0.8) : MeMeetTheme.textMuted)
            }
            .foregroundStyle(active ? .white : MeMeetTheme.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4.5)
            .background(
                Capsule()
                    .fill(active ? Color.white.opacity(0.11) : Color.white.opacity(0.04))
                    .overlay(Capsule().stroke(active ? MeMeetTheme.strongBorder : MeMeetTheme.border))
            )
        }
        .buttonStyle(.plain)
    }

    private func entryRow(_ entry: AppState.UnifiedDictionaryEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(entry.phrase)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(entry.hasCorrections ? MeMeetTheme.waveformGreen : MeMeetTheme.textPrimary)

                if let source = entry.term?.source {
                    Text(source.badgeLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(source == .manual ? MeMeetTheme.textMuted : MeMeetTheme.waveformGreen.opacity(0.9))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.06)))
                }

                if let bundle = entry.term?.appBundleId {
                    Text(bundle.components(separatedBy: ".").last ?? bundle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MeMeetTheme.textMuted)
                }

                Spacer()

                Text("×\(entry.usageCount)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MeMeetTheme.textMuted)

                if entry.hasCorrections {
                    Toggle("", isOn: Binding(
                        get: { entry.isAutoApplyEnabled },
                        set: { enabled in appState.setUnifiedDictionaryAutoApply(entry, enabled: enabled) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .help(appState.tr("Enable auto-replacement", ru: "Включить авто-замену"))
                }

                Button {
                    appState.deleteUnifiedDictionaryEntry(entry)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textMuted)
                }
                .buttonStyle(.plain)
                .help(appState.tr("Delete entry", ru: "Удалить запись"))
            }

            // Attached misheard aliases (auto-replacement rules) + quick "+ alias" button
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(entry.corrections) { pair in
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.uturn.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(MeMeetTheme.textMuted)
                            Text(pair.wrongText)
                                .font(.system(size: 11.5))
                                .foregroundStyle(pair.autoApply ? MeMeetTheme.recordRed.opacity(0.9) : MeMeetTheme.textMuted)
                                .strikethrough(pair.autoApply, color: MeMeetTheme.recordRed.opacity(0.45))
                                .lineLimit(1)
                            Button {
                                appState.deleteCorrectionPair(pair)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(MeMeetTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                            .help(appState.tr("Remove this replacement rule", ru: "Удалить это правило замены"))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.05))
                                .overlay(Capsule().stroke(MeMeetTheme.border))
                        )
                    }

                    Button {
                        inlineAliasDraft = ""
                        addingAliasEntryId = entry.id
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                            Text(entry.hasCorrections
                                ? appState.tr("variant", ru: "вариант")
                                : appState.tr("auto-replace from…", ru: "заменять из…"))
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .strokeBorder(MeMeetTheme.border, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        )
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: Binding(
                        get: { addingAliasEntryId == entry.id },
                        set: { if !$0 { addingAliasEntryId = nil } }
                    )) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(appState.tr("Auto-replace into \"\(entry.phrase)\"", ru: "Авто-замена в «\(entry.phrase)»"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(MeMeetTheme.textPrimary)
                            HStack(spacing: 6) {
                                TextField(
                                    appState.tr("Heard as…", ru: "Если слышит как…"),
                                    text: $inlineAliasDraft
                                )
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(width: 170)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.white.opacity(0.06))
                                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(MeMeetTheme.border))
                                )
                                .onSubmit { commitInlineAlias(for: entry) }

                                Button(appState.tr("Add", ru: "Добавить")) {
                                    commitInlineAlias(for: entry)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(inlineAliasDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        .padding(12)
                        .frame(width: 268)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(MeMeetTheme.cardBg)
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(MeMeetTheme.border))
        )
    }

    private func addEntry() {
        let right = newRightPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrong = newWrongAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !right.isEmpty else { return }
        if wrong.isEmpty {
            appState.addDictionaryTerm(right)
        } else {
            appState.addCorrectionPair(wrong: wrong, right: right)
        }
        newRightPhrase = ""
        newWrongAlias = ""
    }

    private func commitInlineAlias(for entry: AppState.UnifiedDictionaryEntry) {
        let wrong = inlineAliasDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wrong.isEmpty else { return }
        appState.addCorrectionPair(wrong: wrong, right: entry.phrase)
        inlineAliasDraft = ""
        addingAliasEntryId = nil
    }
}

// MARK: - People View (Saved Colleague Voice Profiles)

struct PeopleView: View {
    @ObservedObject var appState: AppState

    private var filteredProfiles: [SpeakerProfile] {
        let q = appState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return appState.speakerProfiles }
        return appState.speakerProfiles.filter {
            $0.name.lowercased().contains(q) || $0.notes.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.tr("People & Voice Profiles", ru: "Люди и голосовые профили"))
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                    Text(appState.tr(
                        "Local 256-dim voiceprints (CoreML WeSpeaker ResNet34). MeMeet automatically recognizes saved speakers on future calls and adds their names to Context Biasing.",
                        ru: "Локальные 256-мерные голосовые профили (CoreML WeSpeaker ResNet34). MeMeet автоматически узнаёт сохранённых собеседников на новых созвонах и добавляет их имена в Context Biasing."
                    ))
                        .font(.system(size: 12.5))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(appState.isDiarizationReady ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
                        .frame(width: 7, height: 7)
                    Text(appState.isDiarizationReady
                        ? appState.tr("WeSpeaker ANE Ready", ru: "WeSpeaker ANE готов")
                        : appState.tr("Diarization models not loaded", ru: "Модели диаризации не загружены"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.05))
                        .overlay(Capsule().stroke(MeMeetTheme.border))
                )
            }

            if filteredProfiles.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "person.wave.2")
                        .font(.system(size: 32))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(appState.tr("No saved voice profiles yet", ru: "Сохранённых голосов пока нет"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text(appState.tr(
                        "After a call, click \"Speaker 1\" in the transcript, enter a name, and enable \"Remember voice\" — their profile will appear here.",
                        ru: "После созвона кликните по «Собеседник 1» в транскрипте, введите имя и отметьте «Запомнить голос» — профиль появится здесь."
                    ))
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filteredProfiles) { profile in
                            let color = MeMeetTheme.speakerColor(clusterId: "profile_\(profile.id)", channel: .remote)
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(color.opacity(0.18))
                                        .frame(width: 34, height: 34)
                                    Text(String(profile.name.prefix(1)).uppercased())
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(color)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(profile.name)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(MeMeetTheme.textPrimary)
                                        Image(systemName: "checkmark.seal.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(color)
                                    }
                                    Text(appState.tr(
                                        "\(profile.sampleCount) voice samples · \(profile.centroid.count)-dim WeSpeaker",
                                        ru: "\(profile.sampleCount) голосовых фрагментов · \(profile.centroid.count)-dim WeSpeaker"
                                    ))
                                        .font(.system(size: 11))
                                        .foregroundStyle(MeMeetTheme.textMuted)
                                }

                                Spacer()

                                Button {
                                    appState.deleteSpeakerProfile(profile)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12))
                                        .foregroundStyle(MeMeetTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                                .help(appState.tr("Delete voice profile", ru: "Удалить голосовой профиль"))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(MeMeetTheme.cardBg)
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(MeMeetTheme.border))
                            )
                        }
                    }
                }
            }
        }
        .padding(24)
    }
}

// MARK: - Standalone Floating Settings Window View

private struct SettingsWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            configure(window: view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            configure(window: nsView?.window)
        }
    }

    private func configure(window: NSWindow?) {
        guard let window else { return }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(red: 0.086, green: 0.090, blue: 0.098, alpha: 1.0)
        window.standardWindowButton(.closeButton)?.isHidden = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = false
        window.standardWindowButton(.zoomButton)?.isHidden = false
    }
}

struct SettingsView: View {
    @ObservedObject var appState: AppState
    @State private var showAddMCPSheet = false
    @State private var newMCPName = ""
    @State private var newMCPCommand = ""
    @State private var newMCPArgs = ""
    @State private var newMCPEnv = ""

    var body: some View {
        HStack(spacing: 0) {
            // Left Settings Sidebar (extends cleanly under native macOS traffic lights)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(SettingsTab.allCases) { tab in
                    let active = appState.selectedSettingsTab == tab
                    Button {
                        appState.selectedSettingsTab = tab
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(active ? .white : MeMeetTheme.accentBlue)
                                .frame(width: 18)
                            Text(tab.title(for: appState.appLanguage))
                                .font(.system(size: 13, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? .white : MeMeetTheme.textPrimary.opacity(0.9))
                            Spacer()
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8.5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(active ? Color(hex: 0x2F7DF6) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                HStack(spacing: 8) {
                    if let appIcon = MeMeetApp.loadAppIconImage() ?? NSApp?.applicationIconImage {
                        Image(nsImage: appIcon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 24, height: 24)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("MeMeet")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.88))
                        Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(MeMeetTheme.textMuted)
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .padding(.horizontal, 10)
            .padding(.top, 46)
            .padding(.bottom, 12)
            .frame(width: 212)
            .background(Color(hex: 0x1C1D20))
            .ignoresSafeArea(.container, edges: .top)

            Rectangle()
                .fill(MeMeetTheme.border)
                .frame(width: 1)
                .ignoresSafeArea()

            // Right Settings Detail Pane
            VStack(spacing: 0) {
                // Slim top header bar aligned horizontally with native traffic lights
                HStack {
                    Text(appState.tr("Settings", ru: "Настройки"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.85))
                    Spacer()
                }
                .padding(.horizontal, 18)
                .frame(height: 38)

                Rectangle()
                    .fill(MeMeetTheme.border)
                    .frame(height: 1)

                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        switch appState.selectedSettingsTab {
                        case .general:
                            generalTab
                        case .hotkeys:
                            hotkeysTab
                        case .ai:
                            aiTab
                        case .permissions:
                            permissionsTab
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 22)
                    .frame(maxWidth: 600, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(hex: 0x161719))
            .ignoresSafeArea(.container, edges: .top)
        }
        .background(SettingsWindowConfigurator())
        .sheet(isPresented: $showAddMCPSheet) {
            addMCPServerSheet
        }
    }

    // MARK: - General Tab

    @ViewBuilder
    private var generalTab: some View {
        settingsSection(appState.tr("Language & Dictation", ru: "Язык и диктовка"), icon: "waveform") {
            settingsRow(
                appState.tr("App language", ru: "Язык интерфейса"),
                subtitle: appState.tr(
                    "Switches the UI language immediately without restarting",
                    ru: "Переключает язык интерфейса сразу без перезапуска"
                )
            ) {
                Picker("", selection: $appState.appLanguage) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Speech recognition language", ru: "Язык распознавания"),
                subtitle: appState.tr(
                    "Defaults to Auto (tinylid detects RU / EN automatically)",
                    ru: "По умолчанию Авто (tinylid сам определяет RU / EN)"
                )
            ) {
                Picker("", selection: $appState.languageMode) {
                    ForEach(LanguageMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(appState.tr("Show live caption above HUD", ru: "Показывать живой текст над HUD")) {
                Toggle("", isOn: $appState.showLiveCaptionAboveHUD)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Show meeting overlay", ru: "Показывать оверлей созвона"),
                subtitle: appState.tr(
                    "Floating bar above all windows during calls with pause, stop, and live transcript",
                    ru: "Плавающая панель поверх всех окон во время созвона с паузой, стопом и живым транскриптом"
                )
            ) {
                Toggle("", isOn: $appState.showMeetingOverlay)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }
        }

        settingsSection(appState.tr("Auto-Learning & Insertion", ru: "Самообучение и вставка"), icon: "sparkles") {
            settingsRow(appState.tr("Smart Context (read active window for tinyasr)", ru: "Smart Context (чтение активного окна для tinyasr)")) {
                Toggle("", isOn: $appState.smartContextEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(appState.tr("Auto-Learn (remember edits after pasting)", ru: "Auto-Learn (запоминать правки после вставки)")) {
                Toggle("", isOn: $appState.autoLearnEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(appState.tr("Auto-paste text into active input", ru: "Автоматически вставлять текст в активное поле")) {
                Toggle("", isOn: $appState.autoPasteEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }
        }
    }

    // MARK: - Hotkeys Tab

    @ViewBuilder
    private var hotkeysTab: some View {
        settingsSection(appState.tr("Dictation Modes", ru: "Режимы диктовки"), icon: "keyboard") {
            settingsRow(
                appState.tr("Push-to-Talk (Hold)", ru: "Удержание (Push-to-Talk)"),
                subtitle: appState.tr(
                    "Hold the key while speaking — release to paste text",
                    ru: "Зажмите клавишу и говорите — отпустите, чтобы вставить текст"
                )
            ) {
                HotkeyRecorderButton(
                    binding: $appState.pushToTalkHotkey,
                    placeholder: appState.tr("Set shortcut…", ru: "Назначить…")
                ) { recording in
                    appState.isRecordingShortcut = recording
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Hands-Free (Toggle)", ru: "Свободные руки (Toggle)"),
                subtitle: appState.tr(
                    "Press once to start — finish by pressing again, tapping the modifier, or clicking ✓",
                    ru: "Нажмите один раз — завершить можно повторно, одиночным тапом модификатора или ✓"
                )
            ) {
                HotkeyRecorderButton(
                    binding: $appState.toggleHotkey,
                    placeholder: appState.tr("Set shortcut…", ru: "Назначить…")
                ) { recording in
                    appState.isRecordingShortcut = recording
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Cancel dictation (optional)", ru: "Отмена диктовки (опционально)"),
                subtitle: appState.tr(
                    "Cancels recording without pasting. Click × to disable",
                    ru: "Отменяет запись без вставки текста. Очистите ×, чтобы отключить"
                )
            ) {
                HotkeyRecorderButton(
                    binding: $appState.cancelHotkey,
                    placeholder: appState.tr("Not set", ru: "Не назначен"),
                    allowEscapeAsBinding: true
                ) { recording in
                    appState.isRecordingShortcut = recording
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("System volume while dictating", ru: "Громкость системы при диктовке"),
                subtitle: appState.tr(
                    "Ducks system audio while speaking and restores afterward (100% = off)",
                    ru: "Приглушает звук на время речи и возвращает обратно (100% — без приглушения)"
                )
            ) {
                HStack(spacing: 10) {
                    Slider(value: duckVolumeBinding, in: 0...100)
                        .frame(width: 132)
                        .controlSize(.small)
                    Text(duckVolumeLabel)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(appState.dictationDuckVolumePercent >= 100 ? MeMeetTheme.textMuted : MeMeetTheme.textPrimary)
                        .frame(width: 38, alignment: .trailing)
                }
                .fixedSize()
            }
        }

        settingsSection(appState.tr("Voice Command (Inline AI)", ru: "Голосовые команды (Inline AI)"), icon: "sparkles") {
            settingsRow(
                appState.tr("Voice Command shortcut", ru: "Хоткей голосовой команды"),
                subtitle: appState.tr(
                    "Rewrite selected text in place, draft replies, or ask about your recorded meetings (supports combo or hold-modifier)",
                    ru: "Переписывает выделенный текст на месте, пишет ответы и отвечает по вашим созвонам (комбинация или удержание модификатора)"
                )
            ) {
                HotkeyRecorderButton(
                    binding: $appState.voiceCommandHotkey,
                    placeholder: appState.tr("Set shortcut…", ru: "Назначить…")
                ) { recording in
                    appState.isRecordingShortcut = recording
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Smart Single-Hotkey Mode (CoreML ANE)", ru: "Умный единый хоткей (CoreML ANE)"),
                subtitle: appState.tr(
                    "Auto-routes your regular dictation hotkey between dictation, rewrites, and actions locally in ~2 ms (with \"Paste as text\" undo)",
                    ru: "Автоматически отличает диктовку от команд и реврайтов на основном хоткее локально за ~2 мс (с кнопкой «Как текст»)"
                )
            ) {
                HStack(spacing: 8) {
                    if appState.smartSingleHotkeyEnabled {
                        Button(appState.tr("Reset", ru: "Сброс")) {
                            appState.resetSmartRouterOverrides()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help(appState.tr("Clear learned \"Paste as text\" exceptions", ru: "Очистить запомненные исключения «Как текст»"))
                    }
                    Toggle("", isOn: $appState.smartSingleHotkeyEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .fixedSize()
                }
            }
        }

        settingsSection(appState.tr("Live Action Mode (Continuous Commands)", ru: "Live-режим команд (постоянное прослушивание)"), icon: "dot.radiowaves.left.and.right") {
            settingsRow(
                appState.tr("Live Action Mode (Toggle)", ru: "Live-режим команд (Toggle)"),
                subtitle: appState.tr(
                    "Separate toggle hotkey for continuous hands-free voice commands (pure action mode, voice Yes/No confirmations)",
                    ru: "Отдельный хоткей для непрерывного управления командами голосом (только команды, подтверждение «Да/Нет» голосом)"
                )
            ) {
                HotkeyRecorderButton(
                    binding: $appState.liveActionHotkey,
                    placeholder: appState.tr("Set shortcut…", ru: "Назначить…")
                ) { recording in
                    appState.isRecordingShortcut = recording
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Speaker echo cancellation (AEC)", ru: "Эхоподавление динамиков (AEC)"),
                subtitle: appState.tr(
                    "Subtracts system audio from the mic in real time via Core Audio Tap so speakers don't trigger false commands",
                    ru: "Вычитает звук динамиков из микрофона в реальном времени через System Audio Tap, чтобы видео/музыка не мешали командам"
                )
            ) {
                HStack(spacing: 8) {
                    if appState.isLiveEchoCancellationActive {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(MeMeetTheme.waveformGreen)
                                .frame(width: 6, height: 6)
                            Text(appState.tr("Active", ru: "Активно"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(MeMeetTheme.waveformGreen)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(MeMeetTheme.waveformGreen.opacity(0.14)))
                    }

                    Picker("", selection: $appState.liveActionEchoCancellationMode) {
                        ForEach(LiveEchoCancellationMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("System volume in Live Mode", ru: "Громкость системы в Live-режиме"),
                subtitle: appState.tr(
                    "Optionally lowers system audio while Live Mode is active and restores afterward (100% = off)",
                    ru: "Приглушает системный звук на время работы Live-режима и возвращает обратно (100% — без приглушения)"
                )
            ) {
                HStack(spacing: 10) {
                    Slider(value: liveDuckVolumeBinding, in: 0...100)
                        .frame(width: 132)
                        .controlSize(.small)
                    Text(liveDuckVolumeLabel)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(appState.liveActionDuckVolumePercent >= 100 ? MeMeetTheme.textMuted : MeMeetTheme.textPrimary)
                        .frame(width: 38, alignment: .trailing)
                }
                .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Auto-stop after inactivity", ru: "Авто-выключение при тишине"),
                subtitle: appState.tr(
                    "Automatically turns off Live Mode if no commands are spoken for this long",
                    ru: "Автоматически выключает Live-режим, если долго нет команд"
                )
            ) {
                Picker("", selection: $appState.liveActionInactivityMinutes) {
                    Text(appState.tr("2 min", ru: "2 мин")).tag(2)
                    Text(appState.tr("4 min", ru: "4 мин")).tag(4)
                    Text(appState.tr("10 min", ru: "10 мин")).tag(10)
                    Text(appState.tr("Off", ru: "Выкл")).tag(0)
                }
                .labelsHidden()
                .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Subtle audio cues", ru: "Звуковые подсказки"),
                subtitle: appState.tr(
                    "Soft macOS chime when commands are accepted, need confirmation, or complete",
                    ru: "Тихие сигналы при принятии команды, показе карточки подтверждения и завершении"
                )
            ) {
                Toggle("", isOn: $appState.liveActionSoundCuesEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }
        }

        LearnedActionAliasesSection(
            aliases: appState.learnedActionAliases,
            isRussian: appState.appLanguage == .russian,
            onDelete: { alias in
                appState.deleteLearnedActionAlias(alias)
            },
            onClearAll: {
                appState.clearLearnedActionAliases()
            }
        )

        LiveCommandInspectorSection(
            entries: appState.liveCommandLogs,
            isRussian: appState.appLanguage == .russian,
            onClear: {
                appState.clearLiveCommandLogs()
            },
            onCopyDiagnostics: {
                appState.copyLiveCommandDiagnostics()
            }
        )

        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .font(.system(size: 13))
                .foregroundStyle(MeMeetTheme.accentBlue)
                .padding(.top, 1)
            Text(appState.tr(
                "Tip: While holding Push-to-Talk, press Space (or your Toggle shortcut) to lock into Hands-Free mode and lift your fingers.",
                ru: "Подсказка: в режиме Push-to-Talk нажмите Space (или вашу Toggle-комбинацию), чтобы зафиксировать запись в «Свободные руки» и убрать пальцы с клавиатуры."
            ))
                .font(.system(size: 11.5))
                .foregroundStyle(MeMeetTheme.textSecondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(MeMeetTheme.infoBg.opacity(0.75))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(MeMeetTheme.accentBlue.opacity(0.25)))
        )
    }

    // MARK: - AI & Models Tab

    @ViewBuilder
    private var aiTab: some View {
        settingsSection(appState.tr("Post-Processing (Offline & Hybrid)", ru: "Постобработка (Offline & Hybrid)"), icon: "brain") {
            settingsRow(
                appState.tr("Dictation polishing", ru: "Полировка диктовки"),
                subtitle: appState.tr(
                    "Optional LLM pass to remove filler words and fix mixed-language terms",
                    ru: "Опциональный LLM-проход для чистки слов-паразитов и новых Ru+En терминов"
                )
            ) {
                Picker("", selection: $appState.llmConfig.dictationMode) {
                    ForEach(LLMProcessingMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Meeting summaries", ru: "Конспекты созвонов (Summary)"),
                subtitle: appState.tr(
                    "Overview, key decisions, and action items after a call",
                    ru: "Резюме, ключевые решения и Action Items после созвона"
                )
            ) {
                Picker("", selection: $appState.llmConfig.meetingSummaryMode) {
                    ForEach(LLMProcessingMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                appState.tr("Voice Command (Inline AI)", ru: "Голосовые команды (Inline AI)"),
                subtitle: appState.tr(
                    "Rewrite selected text in place, compose replies, and query your meetings by voice",
                    ru: "Переписывает выделенный текст на месте, пишет ответы и ищет по созвонам голосом"
                )
            ) {
                Picker("", selection: $appState.llmConfig.voiceCommandMode) {
                    ForEach(LLMProcessingMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }

            if appState.llmConfig.voiceCommandMode != .off {
                Divider().overlay(MeMeetTheme.border)

                settingsRow(
                    appState.tr("Use recorded meetings as context", ru: "Использовать созвоны как контекст"),
                    subtitle: appState.tr(
                        "Automatically searches local meeting transcripts and summaries when your command references a call or colleague",
                        ru: "Автоматически ищет по локальным транскриптам и саммари, когда команда ссылается на созвон или коллегу"
                    )
                ) {
                    Toggle("", isOn: $appState.llmConfig.voiceCommandUseMeetings)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .fixedSize()
                }

                Divider().overlay(MeMeetTheme.border)

                settingsRow(
                    appState.tr("macOS Actions, Shortcuts & MCP", ru: "Действия macOS, Shortcuts и MCP"),
                    subtitle: appState.tr(
                        "Create Apple Notes & Reminders, open apps/links, run Shortcuts, and call MCP tools by voice",
                        ru: "Создание заметок и напоминаний, открытие приложений/ссылок, запуск Shortcuts и MCP-инструментов голосом"
                    )
                ) {
                    Toggle("", isOn: $appState.llmConfig.voiceCommandEnableActions)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .fixedSize()
                }

                if appState.llmConfig.voiceCommandEnableActions {
                    Divider().overlay(MeMeetTheme.border)

                    settingsRow(
                        appState.tr("Confirm before running actions", ru: "Подтверждать перед выполнением"),
                        subtitle: appState.tr(
                            "Shows a quick Run / Cancel card in the HUD for Notes, Reminders, Shortcuts, and MCP tools",
                            ru: "Показывает карточку «Выполнить / Отмена» в HUD для заметок, напоминаний, Shortcuts и MCP"
                        )
                    ) {
                        Toggle("", isOn: $appState.llmConfig.voiceCommandConfirmActions)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .fixedSize()
                    }
                }
            }

            if appState.llmConfig.dictationMode == .offlineLocal || appState.llmConfig.meetingSummaryMode == .offlineLocal || appState.llmConfig.voiceCommandMode == .offlineLocal {
                Divider().overlay(MeMeetTheme.border)

                settingsRow(
                    appState.tr("Offline server (Ollama / LM Studio / MLX)", ru: "Offline сервер (Ollama / LM Studio / MLX)"),
                    subtitle: appState.tr(
                        "Local OpenAI-compatible API — data never leaves your Mac",
                        ru: "Локальный OpenAI-совместимый API без отправки данных в сеть"
                    )
                ) {
                    HStack(spacing: 6) {
                        presetChip("Ollama") {
                            appState.llmConfig.localBaseURL = "http://127.0.0.1:11434/v1"
                            appState.llmConfig.localModel = "qwen2.5:7b"
                        }
                        presetChip("LM Studio") {
                            appState.llmConfig.localBaseURL = "http://127.0.0.1:1234/v1"
                        }
                        presetChip("MLX") {
                            appState.llmConfig.localBaseURL = "http://127.0.0.1:8080/v1"
                        }
                    }
                }

                HStack(spacing: 10) {
                    TextField("http://127.0.0.1:11434/v1", text: $appState.llmConfig.localBaseURL)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)).overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border)))

                    TextField("qwen2.5:7b", text: $appState.llmConfig.localModel)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 170)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)).overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border)))

                    Button(appState.tr("Test", ru: "Тест")) {
                        appState.testLLMConnection(mode: .offlineLocal)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isTestingLLMConnection)
                }
                .padding(.bottom, 10)
            }

            if appState.llmConfig.dictationMode == .cloudHybrid || appState.llmConfig.meetingSummaryMode == .cloudHybrid || appState.llmConfig.voiceCommandMode == .cloudHybrid {
                Divider().overlay(MeMeetTheme.border)

                settingsRow(appState.tr("Cloud provider", ru: "Cloud провайдер")) {
                    Picker("", selection: Binding(
                        get: { appState.llmConfig.cloudProvider },
                        set: { newProvider in
                            appState.llmConfig.cloudProvider = newProvider
                            appState.llmConfig.cloudBaseURL = newProvider.defaultBaseURL
                            appState.llmConfig.cloudModel = newProvider.defaultModel
                        }
                    )) {
                        ForEach(CloudLLMProvider.allCases) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                VStack(alignment: .leading, spacing: 8) {
                    if appState.llmConfig.cloudProvider == .openAICompatible {
                        HStack(spacing: 6) {
                            Text(appState.tr("Preset:", ru: "Пресет:"))
                                .font(.system(size: 11))
                                .foregroundStyle(MeMeetTheme.textMuted)
                            presetChip("OpenAI") {
                                appState.llmConfig.cloudBaseURL = "https://api.openai.com/v1"
                                appState.llmConfig.cloudModel = "gpt-4o-mini"
                            }
                            presetChip("OpenRouter") {
                                appState.llmConfig.cloudBaseURL = "https://openrouter.ai/api/v1"
                                if appState.llmConfig.cloudModel == "gpt-4o-mini" || appState.llmConfig.cloudModel.isEmpty {
                                    appState.llmConfig.cloudModel = "openai/gpt-4o-mini"
                                }
                            }
                            Spacer()
                        }
                    }

                    HStack(spacing: 10) {
                        TextField("Base URL", text: $appState.llmConfig.cloudBaseURL)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)).overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border)))

                        TextField("Model", text: $appState.llmConfig.cloudModel)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minWidth: 215)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)).overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border)))
                    }

                    HStack(spacing: 10) {
                        SecureField(
                            appState.tr("API Key (stored in macOS Keychain)", ru: "API Key (хранится в macOS Keychain)"),
                            text: $appState.cloudAPIKey
                        )
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)).overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border)))

                        Button(appState.tr("Test", ru: "Тест")) {
                            appState.testLLMConnection(mode: .cloudHybrid)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.isTestingLLMConnection)
                    }
                }
                .padding(.bottom, 10)
            }

            if let status = appState.llmConnectionStatus {
                Divider().overlay(MeMeetTheme.border)
                HStack {
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundStyle(appState.llmConnectionSucceeded ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(.vertical, 8)
            }
        }

        if appState.llmConfig.voiceCommandMode != .off && appState.llmConfig.voiceCommandEnableActions {
            settingsSection(appState.tr("Voice Actions, Shortcuts & MCP", ru: "Голосовые действия, Shortcuts и MCP"), icon: "bolt.fill") {
                settingsRow(
                    appState.tr("Apple Shortcuts", ru: "Быстрые команды (Apple Shortcuts)"),
                    subtitle: appState.availableShortcuts.isEmpty
                        ? appState.tr("No shortcuts discovered yet", ru: "Шорткаты пока не найдены")
                        : appState.tr(
                            "\(appState.availableShortcuts.count) shortcuts available: \(appState.availableShortcuts.prefix(4).joined(separator: ", "))",
                            ru: "Доступно \(appState.availableShortcuts.count): \(appState.availableShortcuts.prefix(4).joined(separator: ", "))"
                        )
                ) {
                    Button {
                        appState.refreshInstalledShortcuts()
                    } label: {
                        HStack(spacing: 5) {
                            if appState.isRefreshingShortcuts {
                                ProgressView().controlSize(.mini)
                            }
                            Text(appState.tr("Refresh", ru: "Обновить"))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isRefreshingShortcuts)
                }

                Divider().overlay(MeMeetTheme.border)

                settingsRow(
                    appState.tr("MCP Servers (stdio)", ru: "MCP-серверы (stdio)"),
                    subtitle: appState.tr(
                        "Connect local MCP servers (Linear, Kaiten, Notion, GitHub, Filesystem) to invoke their tools by voice",
                        ru: "Подключите локальные MCP-серверы (Kaiten, Linear, Notion, GitHub), чтобы вызывать их инструменты голосом"
                    )
                ) {
                    Button {
                        newMCPName = ""
                        newMCPCommand = ""
                        newMCPArgs = ""
                        newMCPEnv = ""
                        showAddMCPSheet = true
                    } label: {
                        Label(appState.tr("Add Server", ru: "Добавить"), systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if !appState.mcpServers.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(appState.mcpServers) { server in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(server.name)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(MeMeetTheme.textPrimary)
                                        let count = appState.toolsCount(forMCPServer: server.id)
                                        if count > 0 {
                                            Text("\(count) tools")
                                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(MeMeetTheme.accentBlue)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(Capsule().fill(MeMeetTheme.accentBlue.opacity(0.14)))
                                        }
                                    }
                                    Text(([server.command] + server.arguments).joined(separator: " "))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(MeMeetTheme.textMuted)
                                        .lineLimit(1)
                                    if let st = appState.mcpServerStatus[server.id], !st.isEmpty {
                                        Text(st)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(MeMeetTheme.textSecondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()

                                Button {
                                    appState.refreshMCPServerTools(server)
                                } label: {
                                    if appState.isRefreshingMCPServerId == server.id {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(MeMeetTheme.textSecondary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help(appState.tr("Discover tools", ru: "Обновить список инструментов"))

                                Toggle("", isOn: Binding(
                                    get: { server.isEnabled },
                                    set: { _ in appState.toggleMCPServerEnabled(server) }
                                ))
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .labelsHidden()

                                Button {
                                    appState.deleteMCPServer(server)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(MeMeetTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                                .help(appState.tr("Remove server", ru: "Удалить сервер"))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.white.opacity(0.035))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(MeMeetTheme.border))
                            )
                        }
                    }
                    .padding(.bottom, 10)
                }
            }
        }

        settingsSection(appState.tr("On-Device Local Models", ru: "Локальные модели на устройстве"), icon: "cpu") {
            settingsRow(appState.tr("Speech recognition (tinyasr INT4)", ru: "Распознавание речи (tinyasr INT4)")) {
                statusPill(
                    granted: appState.isEngineReady,
                    okText: engineModelBadge,
                    missingText: appState.tr("Not loaded", ru: "Не загружена")
                )
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(appState.tr("Speaker diarization (CoreML WeSpeaker ANE)", ru: "Диаризация спикеров (CoreML WeSpeaker ANE)")) {
                statusPill(
                    granted: appState.isDiarizationReady,
                    okText: appState.tr("Active", ru: "Активна"),
                    missingText: appState.tr("Not found", ru: "Не найдена")
                )
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(appState.tr("Semantic router & search (CoreML E5 ANE)", ru: "Семантический роутер и поиск (CoreML E5 ANE)")) {
                statusPill(
                    granted: appState.isSemanticRouterReady,
                    okText: appState.tr("Active · 384d", ru: "Активен · 384d"),
                    missingText: appState.tr("Not found", ru: "Не найден")
                )
            }
        }
    }

    // MARK: - Permissions Tab

    @ViewBuilder
    private var permissionsTab: some View {
        settingsSection(appState.tr("macOS Permissions", ru: "Доступ macOS"), icon: "lock.shield") {
            settingsRow(
                appState.tr("Microphone", ru: "Микрофон"),
                subtitle: appState.tr(
                    "Voice dictation and \"Me\" channel on meetings",
                    ru: "Голосовая диктовка и канал «Я» на созвонах"
                )
            ) {
                HStack(spacing: 10) {
                    statusPill(granted: appState.hasMicPermission)
                    if !appState.hasMicPermission {
                        Button(appState.tr("Allow", ru: "Разрешить")) { appState.requestMicPermission() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                "Accessibility",
                subtitle: appState.tr(
                    "Auto-paste, Smart Context, and capturing your edits",
                    ru: "Автовставка текста, Smart Context и захват ваших правок"
                )
            ) {
                HStack(spacing: 10) {
                    statusPill(granted: appState.hasAccessibilityPermission)
                    if !appState.hasAccessibilityPermission {
                        Button(appState.tr("Open Settings", ru: "Открыть настройки")) { appState.requestAccessibilityPermission() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                "System Audio Recording",
                subtitle: appState.tr(
                    "Capture remote speakers on calls via Core Audio Process Tap",
                    ru: "Захват голоса собеседников на созвонах через Core Audio Process Tap"
                )
            ) {
                Button(appState.tr("Open Settings", ru: "Открыть настройки")) {
                    appState.openSystemSettings(pane: "Privacy_AudioCapture")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var engineModelBadge: String {
        if case .ready(let model, let threads, _) = appState.engineStatus {
            return "\(model.replacingOccurrences(of: ".tzf", with: "")) · \(threads)P"
        }
        return appState.tr("Ready", ru: "Готова")
    }

    private func settingsSection<Content: View>(
        _ title: String,
        icon: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.9))
            }
            VStack(spacing: 0) {
                content()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hex: 0x1F2024))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(MeMeetTheme.border))
            )
        }
    }

    private func settingsRow<Control: View>(
        _ label: String,
        subtitle: String? = nil,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MeMeetTheme.textMuted)
                }
            }
            Spacer(minLength: 16)
            control()
                .frame(alignment: .trailing)
        }
        .padding(.vertical, 10)
    }

    private var duckVolumeBinding: Binding<Double> {
        Binding(
            get: { appState.dictationDuckVolumePercent },
            set: { appState.dictationDuckVolumePercent = round($0) }
        )
    }

    private var duckVolumeLabel: String {
        "\(Int(appState.dictationDuckVolumePercent.rounded()))%"
    }

    private var liveDuckVolumeBinding: Binding<Double> {
        Binding(
            get: { appState.liveActionDuckVolumePercent },
            set: { appState.liveActionDuckVolumePercent = round($0) }
        )
    }

    private var liveDuckVolumeLabel: String {
        "\(Int(appState.liveActionDuckVolumePercent.rounded()))%"
    }

    private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(MeMeetTheme.textPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.07))
                    .overlay(Capsule().stroke(MeMeetTheme.border))
            )
            .fixedSize()
    }

    private var addMCPServerSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(appState.tr("Add MCP Server (stdio)", ru: "Добавить MCP-сервер (stdio)"))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(MeMeetTheme.textPrimary)

            VStack(alignment: .leading, spacing: 6) {
                Text(appState.tr("Server name", ru: "Название"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                TextField("e.g. Kaiten, Linear, Filesystem", text: $newMCPName)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(appState.tr("Command", ru: "Команда"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                TextField("e.g. npx, uvx, node, /path/to/server", text: $newMCPCommand)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(appState.tr("Arguments (optional)", ru: "Аргументы (необязательно)"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                TextField("e.g. -y @modelcontextprotocol/server-filesystem ~/Documents", text: $newMCPArgs)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(appState.tr("Environment variables (optional, KEY=VALUE per line)", ru: "Переменные окружения (необязательно, KEY=VALUE построчно)"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                TextEditor(text: $newMCPEnv)
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(height: 68)
                    .padding(4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.white.opacity(0.05))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(MeMeetTheme.border))
                    )
            }

            HStack {
                Spacer()
                Button(appState.tr("Cancel", ru: "Отмена")) {
                    showAddMCPSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button(appState.tr("Add & Connect", ru: "Добавить и подключить")) {
                    appState.addMCPServer(
                        name: newMCPName,
                        command: newMCPCommand,
                        argumentsText: newMCPArgs,
                        environmentText: newMCPEnv
                    )
                    showAddMCPSheet = false
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(
                    newMCPName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    newMCPCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(20)
        .frame(width: 440)
        .preferredColorScheme(.dark)
    }

    private func statusPill(granted: Bool, okText: String? = nil, missingText: String? = nil) -> some View {
        let resolvedOk = okText ?? appState.tr("Granted", ru: "Разрешено")
        let resolvedMissing = missingText ?? appState.tr("Not granted", ru: "Не выдано")
        return Text(granted ? resolvedOk : resolvedMissing)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(granted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(
                Capsule().fill((granted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber).opacity(0.14))
            )
    }
}
