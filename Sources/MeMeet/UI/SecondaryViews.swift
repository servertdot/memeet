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

// MARK: - Meetings Placeholder (Stage 2 Preview)

struct MeetingsPlaceholderView: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "person.2.wave.2.fill")
                .font(.system(size: 42))
                .foregroundStyle(MeMeetTheme.accentBlue)
            Text("Meetings & Diarization — Этап 2")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(MeMeetTheme.textPrimary)
            Text("На следующем этапе сюда добавится двухканальная запись созвонов (микрофон «Я» + системный звук через Core Audio Process Tap), разделение нескольких собеседников по голосу, профили коллег и генерация саммари (Offline / Hybrid LLM).")
                .font(.system(size: 13))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
            Spacer()
        }
        .padding(32)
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
                        subtitle: "Нажмите один раз и уберите руки — нажмите снова или ✓ на HUD"
                    ) {
                        HotkeyRecorderButton(
                            binding: $appState.toggleHotkey,
                            placeholder: "Назначить…"
                        ) { recording in
                            appState.isRecordingShortcut = recording
                        }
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
