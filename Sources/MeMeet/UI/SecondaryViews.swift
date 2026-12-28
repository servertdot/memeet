import SwiftUI
import MeMeetCore

// MARK: - Dictionary View (Personal Vocabulary -> tinyasr Context Biasing)

struct DictionaryView: View {
    @ObservedObject var appState: AppState
    @State private var newPhrase: String = ""

    private var filteredTerms: [DictionaryTerm] {
        let q = appState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return appState.dictionaryTerms }
        return appState.dictionaryTerms.filter {
            $0.phrase.lowercased().contains(q) || ($0.appBundleId?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Personal Dictionary")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Text("Эти слова передаются в Context Biasing (Aho-Corasick) движка tinyasr во время beam search. Пополняется вручную и автоматически из ваших правок.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
            }

            HStack(spacing: 10) {
                TextField("Добавить термин, имя или англицизм (например: TinyASR, Granola)…", text: $newPhrase)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(MeMeetTheme.cardBg)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(MeMeetTheme.border))
                    )
                    .onSubmit(addTerm)

                Button(action: addTerm) {
                    Label("Add", systemImage: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(MeMeetTheme.accentBlue))
                }
                .buttonStyle(.plain)
                .disabled(newPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if filteredTerms.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "character.book.closed")
                        .font(.system(size: 30))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text("Словарь пока пуст")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text("Добавьте нужные слова сверху или просто исправьте любую диктовку — MeMeet сам выучит термины.")
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredTerms) { term in
                            HStack(spacing: 12) {
                                Text(term.phrase)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(MeMeetTheme.textPrimary)

                                Text(term.source.badgeLabel)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(term.source == .manual ? MeMeetTheme.textSecondary : MeMeetTheme.waveformGreen)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.white.opacity(0.06)))

                                if let bundle = term.appBundleId {
                                    Text(bundle.components(separatedBy: ".").last ?? bundle)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(MeMeetTheme.textMuted)
                                }

                                Spacer()

                                Text("×\(term.usageCount)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(MeMeetTheme.textMuted)

                                Button {
                                    appState.deleteDictionaryTerm(term)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12))
                                        .foregroundStyle(MeMeetTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(MeMeetTheme.cardBg)
                                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(MeMeetTheme.border))
                            )
                        }
                    }
                }
            }
        }
        .padding(24)
    }

    private func addTerm() {
        appState.addDictionaryTerm(newPhrase)
        newPhrase = ""
    }
}

// MARK: - Corrections View (Auto-Learned Error -> Right Replacement Pairs)

struct CorrectionsView: View {
    @ObservedObject var appState: AppState
    @State private var wrongText: String = ""
    @State private var rightText: String = ""

    private var filteredPairs: [CorrectionPair] {
        let q = appState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return appState.correctionPairs }
        return appState.correctionPairs.filter {
            $0.wrongText.lowercased().contains(q) || $0.rightText.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Learned Corrections")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Text("Пары замен, выученные из ваших правок (например: «с пещеркой нишен» → «speech recognition», «Гранула» → «Granola»). Применяются мгновенно после распознавания.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
            }

            HStack(spacing: 8) {
                TextField("Ошибочно (напр. Гранула)", text: $wrongText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(MeMeetTheme.cardBg)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(MeMeetTheme.border))
                    )

                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textMuted)

                TextField("Правильно (напр. Granola)", text: $rightText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(MeMeetTheme.cardBg)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(MeMeetTheme.border))
                    )
                    .onSubmit(addPair)

                Button(action: addPair) {
                    Label("Add Rule", systemImage: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(MeMeetTheme.accentBlue))
                }
                .buttonStyle(.plain)
                .disabled(wrongText.trimmingCharacters(in: .whitespaces).isEmpty || rightText.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if filteredPairs.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 30))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text("Авто-замен пока нет")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text("Когда вы исправляете вставленный текст или транскрипт, MeMeet автоматически создаёт здесь правило.")
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredPairs) { pair in
                            HStack(spacing: 12) {
                                Text(pair.wrongText)
                                    .font(.system(size: 13))
                                    .foregroundStyle(MeMeetTheme.recordRed.opacity(0.9))
                                    .strikethrough(pair.autoApply, color: MeMeetTheme.recordRed.opacity(0.5))

                                Image(systemName: "arrow.right")
                                    .font(.system(size: 11))
                                    .foregroundStyle(MeMeetTheme.textMuted)

                                Text(pair.rightText)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(MeMeetTheme.waveformGreen)

                                Spacer()

                                Text("×\(pair.confirmCount)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(MeMeetTheme.textMuted)

                                Toggle("", isOn: Binding(
                                    get: { pair.autoApply },
                                    set: { _ in appState.toggleCorrectionAutoApply(pair) }
                                ))
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .labelsHidden()

                                Button {
                                    appState.deleteCorrectionPair(pair)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12))
                                        .foregroundStyle(MeMeetTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(MeMeetTheme.cardBg)
                                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(MeMeetTheme.border))
                            )
                        }
                    }
                }
            }
        }
        .padding(24)
    }

    private func addPair() {
        appState.addCorrectionPair(wrong: wrongText, right: rightText)
        wrongText = ""
        rightText = ""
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
                    Text("People & Voice Profiles")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                    Text("Локальные 256-мерные голосовые профили (CoreML WeSpeaker ResNet34). MeMeet автоматически узнаёт сохранённых собеседников на новых созвонах и добавляет их имена в Context Biasing.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(appState.isDiarizationReady ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
                        .frame(width: 7, height: 7)
                    Text(appState.isDiarizationReady ? "WeSpeaker ANE Ready" : "Модели диаризации не загружены")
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
                    Text("Сохранённых голосов пока нет")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text("После созвона кликните по «Собеседник 1» в транскрипте, введите имя и отметьте «Запомнить голос» — профиль появится здесь.")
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
                                    Text("\(profile.sampleCount) голосовых фрагментов · \(profile.centroid.count)-dim WeSpeaker")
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
                                .help("Удалить голосовой профиль")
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
                            Text(tab.title)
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
                    Text("Settings")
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
    }

    // MARK: - General Tab

    @ViewBuilder
    private var generalTab: some View {
        settingsSection("Диктовка и звук", icon: "waveform") {
            settingsRow(
                "Язык распознавания",
                subtitle: "По умолчанию Авто (tinylid сам определяет RU / EN)"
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

            settingsRow(
                "Громкость системы при диктовке",
                subtitle: "Приглушает звук на время речи и возвращает обратно (100% — без приглушения)"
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

            Divider().overlay(MeMeetTheme.border)

            settingsRow("Показывать живой текст над HUD") {
                Toggle("", isOn: $appState.showLiveCaptionAboveHUD)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                "Show meeting overlay",
                subtitle: "Плавающая панель поверх всех окон во время созвона с паузой, стопом и живым транскриптом"
            ) {
                Toggle("", isOn: $appState.showMeetingOverlay)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }
        }

        settingsSection("Самообучение и вставка", icon: "sparkles") {
            settingsRow("Smart Context (чтение активного окна для tinyasr)") {
                Toggle("", isOn: $appState.smartContextEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow("Auto-Learn (запоминать правки после вставки)") {
                Toggle("", isOn: $appState.autoLearnEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow("Автоматически вставлять текст в активное поле") {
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
        settingsSection("Режимы диктовки", icon: "keyboard") {
            settingsRow(
                "Удержание (Push-to-Talk)",
                subtitle: "Зажмите клавишу и говорите — отпустите, чтобы вставить текст"
            ) {
                HotkeyRecorderButton(
                    binding: $appState.pushToTalkHotkey,
                    placeholder: "Назначить…"
                ) { recording in
                    appState.isRecordingShortcut = recording
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                "Свободные руки (Toggle)",
                subtitle: "Нажмите один раз — завершить можно повторно, одиночным тапом модификатора или ✓"
            ) {
                HotkeyRecorderButton(
                    binding: $appState.toggleHotkey,
                    placeholder: "Назначить…"
                ) { recording in
                    appState.isRecordingShortcut = recording
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                "Отмена диктовки (опционально)",
                subtitle: "Отменяет запись без вставки текста. Очистите ×, чтобы отключить"
            ) {
                HotkeyRecorderButton(
                    binding: $appState.cancelHotkey,
                    placeholder: "Не назначен",
                    allowEscapeAsBinding: true
                ) { recording in
                    appState.isRecordingShortcut = recording
                }
            }
        }

        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .font(.system(size: 13))
                .foregroundStyle(MeMeetTheme.accentBlue)
                .padding(.top, 1)
            Text("Подсказка: в режиме Push-to-Talk нажмите Space (или вашу Toggle-комбинацию), чтобы зафиксировать запись в «Свободные руки» и убрать пальцы с клавиатуры.")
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
        settingsSection("Постобработка (Offline & Hybrid)", icon: "brain") {
            settingsRow(
                "Полировка диктовки",
                subtitle: "Опциональный LLM-проход для чистки слов-паразитов и новых Ru+En терминов"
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
                "Конспекты созвонов (Summary)",
                subtitle: "Резюме, ключевые решения и Action Items после созвона"
            ) {
                Picker("", selection: $appState.llmConfig.meetingSummaryMode) {
                    ForEach(LLMProcessingMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }

            if appState.llmConfig.dictationMode == .offlineLocal || appState.llmConfig.meetingSummaryMode == .offlineLocal {
                Divider().overlay(MeMeetTheme.border)

                settingsRow(
                    "Offline сервер (Ollama / LM Studio / MLX)",
                    subtitle: "Локальный OpenAI-совместимый API без отправки данных в сеть"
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

                    Button("Тест") {
                        appState.testLLMConnection(mode: .offlineLocal)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isTestingLLMConnection)
                }
                .padding(.bottom, 10)
            }

            if appState.llmConfig.dictationMode == .cloudHybrid || appState.llmConfig.meetingSummaryMode == .cloudHybrid {
                Divider().overlay(MeMeetTheme.border)

                settingsRow("Cloud провайдер") {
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
                            Text("Пресет:")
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
                        SecureField("API Key (хранится в macOS Keychain)", text: $appState.cloudAPIKey)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)).overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border)))

                        Button("Тест") {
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
                        .foregroundStyle(status.hasPrefix("Успешно") ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(.vertical, 8)
            }
        }

        settingsSection("Локальные модели на устройстве", icon: "cpu") {
            settingsRow("Распознавание речи (tinyasr INT4)") {
                statusPill(
                    granted: appState.isEngineReady,
                    okText: engineModelBadge,
                    missingText: "Не загружена"
                )
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow("Диаризация спикеров (CoreML WeSpeaker ANE)") {
                statusPill(
                    granted: appState.isDiarizationReady,
                    okText: "Активна",
                    missingText: "Не найдена"
                )
            }
        }
    }

    // MARK: - Permissions Tab

    @ViewBuilder
    private var permissionsTab: some View {
        settingsSection("Доступ macOS", icon: "lock.shield") {
            settingsRow(
                "Микрофон",
                subtitle: "Голосовая диктовка и канал «Я» на созвонах"
            ) {
                HStack(spacing: 10) {
                    statusPill(granted: appState.hasMicPermission)
                    if !appState.hasMicPermission {
                        Button("Разрешить") { appState.requestMicPermission() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                "Accessibility",
                subtitle: "Автовставка текста, Smart Context и захват ваших правок"
            ) {
                HStack(spacing: 10) {
                    statusPill(granted: appState.hasAccessibilityPermission)
                    if !appState.hasAccessibilityPermission {
                        Button("Открыть настройки") { appState.requestAccessibilityPermission() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }

            Divider().overlay(MeMeetTheme.border)

            settingsRow(
                "System Audio Recording",
                subtitle: "Захват голоса собеседников на созвонах через Core Audio Process Tap"
            ) {
                Button("Открыть настройки") {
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
        return "Готова"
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

    private func statusPill(granted: Bool, okText: String = "Разрешено", missingText: String = "Не выдано") -> some View {
        Text(granted ? okText : missingText)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(granted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(
                Capsule().fill((granted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber).opacity(0.14))
            )
    }
}
