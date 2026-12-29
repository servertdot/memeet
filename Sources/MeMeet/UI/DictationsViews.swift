import SwiftUI
import AppKit
import MeMeetCore

// MARK: - Middle Column: Dictation List

struct DictationListView: View {
    @ObservedObject var appState: AppState

    private var groupedDictations: [(label: String, items: [DictationRecord])] {
        let cal = Calendar.current
        let df = DateFormatter()
        df.locale = appState.appLanguage.locale
        df.dateFormat = appState.appLanguage == .russian ? "d MMM yyyy" : "MMM d, yyyy"

        var groups: [(String, [DictationRecord])] = []
        var indexByKey: [String: Int] = [:]

        for item in appState.filteredDictations {
            let label: String
            if cal.isDateInToday(item.createdAt) {
                label = appState.tr("TODAY", ru: "СЕГОДНЯ")
            } else if cal.isDateInYesterday(item.createdAt) {
                label = appState.tr("YESTERDAY", ru: "ВЧЕРА")
            } else {
                label = df.string(from: item.createdAt).uppercased(with: appState.appLanguage.locale)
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
            HStack {
                Text(appState.tr("All Dictations", ru: "Все диктовки"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Spacer()
                Text("\(appState.filteredDictations.count)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().overlay(MeMeetTheme.border)

            if appState.filteredDictations.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "waveform")
                        .font(.system(size: 28))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(appState.tr("No dictations yet", ru: "Нет диктовок"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text(appState.tr(
                        "Click Record or press \(appState.primaryHotkeySummary)\nto start speaking.",
                        ru: "Нажмите Запись или \(appState.primaryHotkeySummary),\nчтобы начать говорить."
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
                        ForEach(groupedDictations, id: \.label) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.label)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(MeMeetTheme.textMuted)
                                    .padding(.horizontal, 10)

                                ForEach(group.items) { record in
                                    dictationRow(record)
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

    private func dictationRow(_ record: DictationRecord) -> some View {
        let isSelected = appState.selectedDictation?.id == record.id
        return Button {
            appState.selectedDictationId = record.id
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(record.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    if let appName = record.appName, !appName.isEmpty {
                        Text(appName)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MeMeetTheme.textMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                HStack(spacing: 5) {
                    Text(formatTime(record.createdAt))
                    Text("·")
                    Text(formatDuration(record.durationMs, language: appState.appLanguage))
                    Text("·")
                    Text(record.language.uppercased())
                    if record.editedText != nil {
                        Text(appState.tr("· Edited", ru: "· Изменено"))
                            .foregroundStyle(MeMeetTheme.accentBlue)
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(MeMeetTheme.textMuted)

                Text(record.displayText)
                    .font(.system(size: 12))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .lineLimit(2)
                    .padding(.top, 2)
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

// MARK: - Right Column: Dictation Detail & Interactive Learning

struct DictationDetailView: View {
    @ObservedObject var appState: AppState
    @State private var draftText: String = ""
    @State private var showRawDiff: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                permissionBanners

                if let banner = appState.lastLearningBanner {
                    learningSuccessBanner(banner)
                }

                if let record = appState.selectedDictation {
                    detailHeader(record)
                    transcriptEditorCard(record)

                    if record.rawText != record.displayText {
                        rawComparisonCard(record)
                    }
                } else {
                    emptyDetailState
                }
            }
            .padding(24)
        }
        .onAppear { syncDraft() }
        .onChange(of: appState.selectedDictation?.id) { _, _ in syncDraft() }
        .onChange(of: appState.selectedDictation?.displayText) { _, _ in syncDraft() }
    }

    private func syncDraft() {
        draftText = appState.selectedDictation?.displayText ?? ""
    }

    @ViewBuilder
    private var permissionBanners: some View {
        if !appState.hasMicPermission {
            calloutCard(
                icon: "mic.slash.fill",
                tint: MeMeetTheme.warningAmber,
                background: MeMeetTheme.warningBg,
                title: appState.tr("Microphone access required", ru: "Нужен доступ к микрофону"),
                subtitle: appState.tr(
                    "Allow MeMeet to access your microphone for local speech transcription with tinyasr.",
                    ru: "Разрешите MeMeet доступ к микрофону, чтобы записывать голос для локальной расшифровки через tinyasr."
                ),
                buttonTitle: appState.tr("Allow Microphone", ru: "Разрешить микрофон")
            ) {
                appState.requestMicPermission()
            }
        } else if !appState.hasAccessibilityPermission {
            calloutCard(
                icon: "hand.raised.fill",
                tint: MeMeetTheme.warningAmber,
                background: MeMeetTheme.warningBg,
                title: appState.tr(
                    "Enable Accessibility for auto-paste & auto-learning",
                    ru: "Включите Accessibility для автовставки и автообучения"
                ),
                subtitle: appState.tr(
                    "Without Accessibility, text is copied to your clipboard. With it enabled, MeMeet pastes directly, reads Smart Context, and learns from your edits.",
                    ru: "Без Accessibility текст будет копироваться в буфер. С разрешением MeMeet сам вставляет текст, читает Smart Context и запоминает ваши правки."
                ),
                buttonTitle: appState.tr("Open Accessibility Settings", ru: "Открыть настройки Accessibility")
            ) {
                appState.requestAccessibilityPermission()
            }
        }
    }

    private func learningSuccessBanner(_ summary: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(MeMeetTheme.waveformGreen)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(appState.tr("MeMeet learned from your edit", ru: "MeMeet запомнил правку"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Text(appState.tr(
                    "Added to dictionary and auto-corrections: \(summary)",
                    ru: "Добавлено в словарь и авто-замены: \(summary)"
                ))
                    .font(.system(size: 12))
                    .foregroundStyle(MeMeetTheme.textSecondary)
            }
            Spacer()
            Button {
                appState.lastLearningBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(MeMeetTheme.infoBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(MeMeetTheme.accentBlue.opacity(0.35), lineWidth: 1)
                )
        )
    }

    private func calloutCard(
        icon: String,
        tint: Color,
        background: Color,
        title: String,
        subtitle: String,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
            }
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textSecondary)
            Button(action: action) {
                Text(buttonTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(MeMeetTheme.accentBlue))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(background)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(tint.opacity(0.32), lineWidth: 1)
                )
        )
    }

    private func detailHeader(_ record: DictationRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.badge.mic")
                        .font(.system(size: 16))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                    Text(record.title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                }
                Spacer()

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(record.displayText, forType: .string)
                    appState.showHUDToast(appState.tr("Copied to clipboard", ru: "Скопировано в буфер"))
                } label: {
                    Label(appState.tr("Copy", ru: "Копировать"), systemImage: "doc.on.doc")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Color.white.opacity(0.06))
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(MeMeetTheme.border))
                        )
                }
                .buttonStyle(.plain)

                Button {
                    appState.deleteDictation(record)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MeMeetTheme.textMuted)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .help(appState.tr("Delete dictation", ru: "Удалить запись"))
            }

            // Metadata row
            HStack(spacing: 14) {
                Label(formatDateTime(record.createdAt, language: appState.appLanguage), systemImage: "calendar")
                Label(formatDuration(record.durationMs, language: appState.appLanguage), systemImage: "clock")
                Label(record.language.uppercased(), systemImage: "globe")
                if let app = record.appName, !app.isEmpty {
                    Label(app, systemImage: "app.dashed")
                }
                if record.contextPhrasesCount > 0 {
                    Label(appState.tr("Context: \(record.contextPhrasesCount)", ru: "Контекст: \(record.contextPhrasesCount)"), systemImage: "text.magnifyingglass")
                }
                if record.appliedCorrectionsCount > 0 {
                    Label(appState.tr("Auto-fixed: \(record.appliedCorrectionsCount)", ru: "Авто-замены: \(record.appliedCorrectionsCount)"), systemImage: "wand.and.stars")
                        .foregroundStyle(MeMeetTheme.waveformGreen)
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(MeMeetTheme.textSecondary)
        }
    }

    private func transcriptEditorCard(_ record: DictationRecord) -> some View {
        let hasUnsavedChanges = draftText.trimmingCharacters(in: .whitespacesAndNewlines) !=
            record.displayText.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(appState.tr("Transcript", ru: "Транскрипт"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Spacer()
                Text(appState.tr(
                    "Fix any typo and click Save & Learn",
                    ru: "Отредактируйте ошибку и нажмите «Сохранить и обучить»"
                ))
                    .font(.system(size: 11.5))
                    .foregroundStyle(MeMeetTheme.textMuted)
            }

            TextEditor(text: $draftText)
                .font(.system(size: 12.5))
                .lineSpacing(3)
                .foregroundStyle(MeMeetTheme.textPrimary)
                .scrollContentBackground(.hidden)
                .padding(12)
                .frame(minHeight: 190)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(MeMeetTheme.cardBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(hasUnsavedChanges ? MeMeetTheme.accentBlue.opacity(0.6) : MeMeetTheme.border, lineWidth: 1)
                        )
                )

            HStack {
                Spacer()
                Button(appState.tr("Cancel", ru: "Отмена")) {
                    draftText = record.displayText
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color.white.opacity(0.06))
                )
                .disabled(!hasUnsavedChanges)
                .opacity(hasUnsavedChanges ? 1.0 : 0.45)

                Button {
                    appState.saveManualTranscriptEdit(record: record, editedText: draftText)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11))
                        Text(appState.tr("Save & Learn", ru: "Сохранить и обучить"))
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(hasUnsavedChanges ? MeMeetTheme.accentBlue : MeMeetTheme.accentBlue.opacity(0.35))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!hasUnsavedChanges)
            }
        }
    }

    private func rawComparisonCard(_ record: DictationRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showRawDiff.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showRawDiff ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(appState.tr(
                        "Raw tinyasr output (before edits and auto-corrections)",
                        ru: "Исходный вывод tinyasr (до правок и авто-замен)"
                    ))
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                }
                .foregroundStyle(MeMeetTheme.textSecondary)
            }
            .buttonStyle(.plain)

            if showRawDiff {
                Text(record.rawText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MeMeetTheme.textMuted)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.white.opacity(0.03))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(MeMeetTheme.border))
                    )
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.white.opacity(0.02))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(MeMeetTheme.border))
        )
    }

    private var emptyDetailState: some View {
        VStack(spacing: 12) {
            Spacer().frame(height: 80)
            Image(systemName: "waveform.and.mic")
                .font(.system(size: 40))
                .foregroundStyle(MeMeetTheme.recordGreen.opacity(0.8))
            Text(appState.tr("Ready to dictate", ru: "Готов к диктовке"))
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(MeMeetTheme.textPrimary)
            Text(appState.tr(
                "Click the green Record button on the left or press \(appState.primaryHotkeySummary) in any app.\nFix any word — MeMeet automatically learns it in your dictionary.",
                ru: "Нажмите зелёную кнопку Запись слева или \(appState.primaryHotkeySummary) в любом приложении.\nИсправляйте слова — MeMeet автоматически запомнит их в словаре."
            ))
                .font(.system(size: 13))
                .foregroundStyle(MeMeetTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Formatting Helpers

private func formatTime(_ date: Date) -> String {
    let df = DateFormatter()
    df.dateFormat = "HH:mm"
    return df.string(from: date)
}

private func formatDateTime(_ date: Date, language: AppLanguage) -> String {
    let df = DateFormatter()
    df.locale = language.locale
    df.dateFormat = language == .russian ? "d MMM yyyy, HH:mm" : "MMM d, yyyy 'at' HH:mm"
    return df.string(from: date)
}

private func formatDuration(_ ms: Int, language: AppLanguage) -> String {
    let sec = max(1, ms / 1000)
    if sec < 60 { return language == .russian ? "\(sec)с" : "\(sec)s" }
    let m = sec / 60
    let s = sec % 60
    return language == .russian ? "\(m)м \(s)с" : "\(m)m \(s)s"
}
