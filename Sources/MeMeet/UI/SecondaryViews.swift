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

// MARK: - Settings View

struct SettingsView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Settings")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(MeMeetTheme.textPrimary)

                settingsSection("Горячие клавиши") {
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
                        "Отмена диктовки по Esc",
                        subtitle: "Нажатие Esc во время речи отменяет диктовку без вставки текста"
                    ) {
                        Toggle("", isOn: $appState.cancelDictationWithEscape)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .fixedSize()
                    }
                }

                settingsSection("Диктовка и язык") {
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

                    settingsRow("Показывать живой текст над HUD") {
                        Toggle("", isOn: $appState.showLiveCaptionAboveHUD)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .fixedSize()
                    }

                    Divider().overlay(MeMeetTheme.border)

                    settingsRow(
                        "Громкость системы при диктовке",
                        subtitle: "Приглушает звук на время речи и возвращает обратно (100% — без приглушения)"
                    ) {
                        HStack(spacing: 10) {
                            Slider(value: $appState.dictationDuckVolumePercent, in: 0...100, step: 1)
                                .frame(width: 140)
                                .controlSize(.small)
                            Text(duckVolumeLabel)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(appState.dictationDuckVolumePercent >= 100 ? MeMeetTheme.textMuted : MeMeetTheme.textPrimary)
                                .frame(width: 42, alignment: .trailing)
                        }
                        .fixedSize()
                    }
                }

                settingsSection("Самообучение и контекст") {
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

                    settingsRow("Автоматически вставлять текст в активное окно") {
                        Toggle("", isOn: $appState.autoPasteEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .fixedSize()
                    }
                }

                settingsSection("AI и постобработка (Offline & Hybrid)") {
                    settingsRow(
                        "Полировка диктовки",
                        subtitle: "Чистка Ru+En терминов и слов-паразитов с учётом ваших правок"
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
                        subtitle: "Резюме, решения и Action Items после созвона"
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

                        VStack(spacing: 8) {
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
                                    .frame(width: 190)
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
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }
                }

                settingsSection("Права macOS") {
                    settingsRow("Микрофон") {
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

                    settingsRow("Accessibility (автовставка, Smart Context, правки)") {
                        HStack(spacing: 10) {
                            statusPill(granted: appState.hasAccessibilityPermission)
                            if !appState.hasAccessibilityPermission {
                                Button("Открыть настройки") { appState.requestAccessibilityPermission() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 740, alignment: .leading)
        }
    }

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textSecondary)
            VStack(spacing: 0) {
                content()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(MeMeetTheme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(MeMeetTheme.border))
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

    private var duckVolumeLabel: String {
        "\(Int(appState.dictationDuckVolumePercent.rounded()))%"
    }

    private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(MeMeetTheme.textPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.07))
                    .overlay(Capsule().stroke(MeMeetTheme.border))
            )
    }

    private func statusPill(granted: Bool) -> some View {
        Text(granted ? "Разрешено" : "Не выдано")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(granted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(
                Capsule().fill((granted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber).opacity(0.14))
            )
    }
}
