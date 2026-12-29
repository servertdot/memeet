import SwiftUI
import AppKit
import MeMeetCore

struct GlobalMeetingsChatView: View {
    @ObservedObject var appState: AppState
    var onClose: (() -> Void)? = nil

    @Environment(\.openWindow) private var openWindow
    @State private var draft: String = ""
    @FocusState private var isComposerFocused: Bool

    private var store: GlobalMeetingsChatStore {
        appState.globalChatStore
    }

    private var activeThread: GlobalChatThread? {
        guard let selectedId = store.selectedThreadId else { return nil }
        return store.threads.first { $0.id == selectedId }
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        !trimmedDraft.isEmpty && !store.isStreaming
    }

    private var indexedMeetingsSubtitle: String {
        let count = appState.meetings.count
        if appState.appLanguage == .russian {
            return "Поиск по \(count) \(russianMeetingsNoun(count)) (FTS5 + Semantic RAG)"
        }
        let noun = count == 1 ? "meeting" : "meetings"
        return "Searching across \(count) \(noun) (FTS5 + Semantic RAG)"
    }

    private var activeModelLabel: String {
        let mode: LLMProcessingMode = appState.llmConfig.meetingSummaryMode != .off
            ? appState.llmConfig.meetingSummaryMode
            : appState.llmConfig.dictationMode
        switch mode {
        case .off:
            return appState.tr("No LLM", ru: "Нет LLM")
        case .offlineLocal:
            return "Offline · \(appState.llmConfig.localModel)"
        case .cloudHybrid:
            return "Hybrid · \(appState.llmConfig.cloudModel)"
        }
    }

    private var activeModelIcon: String {
        let mode: LLMProcessingMode = appState.llmConfig.meetingSummaryMode != .off
            ? appState.llmConfig.meetingSummaryMode
            : appState.llmConfig.dictationMode
        switch mode {
        case .off: return "exclamationmark.circle"
        case .offlineLocal: return "desktopcomputer"
        case .cloudHybrid: return "cloud"
        }
    }

    private struct SuggestedPrompt: Identifiable {
        let id: String
        let icon: String
        let iconColor: Color
        let text: String
    }

    private var suggestedPrompts: [SuggestedPrompt] {
        if appState.appLanguage == .russian {
            return [
                SuggestedPrompt(
                    id: "decisions",
                    icon: "checkmark.seal",
                    iconColor: MeMeetTheme.accentBlue,
                    text: "Какие ключевые решения мы приняли на последних созвонах?"
                ),
                SuggestedPrompt(
                    id: "actions",
                    icon: "checklist",
                    iconColor: MeMeetTheme.recordGreen,
                    text: "Выпиши все открытые задачи по созвонам"
                ),
                SuggestedPrompt(
                    id: "architecture",
                    icon: "cpu",
                    iconColor: Color(hex: 0xA855F7),
                    text: "Собери итоги последних обсуждений по архитектуре"
                ),
                SuggestedPrompt(
                    id: "release",
                    icon: "person.2",
                    iconColor: MeMeetTheme.warningAmber,
                    text: "Кто отвечает за задачи по релизу?"
                )
            ]
        }
        return [
            SuggestedPrompt(
                id: "decisions",
                icon: "checkmark.seal",
                iconColor: MeMeetTheme.accentBlue,
                text: "What key decisions did we make recently?"
            ),
            SuggestedPrompt(
                id: "actions",
                icon: "checklist",
                iconColor: MeMeetTheme.recordGreen,
                text: "List all open action items across meetings"
            ),
            SuggestedPrompt(
                id: "architecture",
                icon: "cpu",
                iconColor: Color(hex: 0xA855F7),
                text: "Summarize our latest discussions on architecture"
            ),
            SuggestedPrompt(
                id: "release",
                icon: "person.2",
                iconColor: MeMeetTheme.warningAmber,
                text: "Who took ownership of the release tasks?"
            )
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(MeMeetTheme.border)
                .frame(height: 1)

            if store.messages.isEmpty && !store.isStreaming {
                emptyStateView
            } else {
                conversationFeed
            }

            if let errorMessage = store.errorMessage, !errorMessage.isEmpty {
                errorBanner(errorMessage)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
            }

            Rectangle()
                .fill(MeMeetTheme.border)
                .frame(height: 1)

            composerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MeMeetTheme.detailBg)
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            // Left: Icon + Title + Indexed Count Subtitle
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .fill(MeMeetTheme.accentBlue.opacity(0.15))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                .stroke(MeMeetTheme.accentBlue.opacity(0.32), lineWidth: 1)
                        )
                    Image(systemName: "sparkles")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                }
                .frame(width: 32, height: 32)
                .fixedSize()

                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.tr("Ask All Meetings", ru: "Спроси по всем созвонам"))
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Text(indexedMeetingsSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .layoutPriority(2)
            }

            Spacer(minLength: 8)

            // Right: Thread Switcher + New Chat + Active Model + Optional Close
            HStack(spacing: 8) {
                threadSwitcherMenu

                Button {
                    store.createNewThread()
                    isComposerFocused = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 11.5, weight: .medium))
                        Text(appState.tr("New Chat", ru: "Новый чат"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(Color.white.opacity(0.06))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                    .stroke(MeMeetTheme.border, lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(appState.tr("Start a new cross-meeting chat", ru: "Начать новый чат по всем созвонам"))

                Button {
                    appState.selectedSettingsTab = .ai
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: activeModelIcon)
                            .font(.system(size: 10.5))
                        Text(activeModelLabel)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: 110)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.045))
                            .overlay(Capsule().stroke(MeMeetTheme.border, lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
                .help(appState.tr("Configure model in Settings → AI & Models", ru: "Настроить модель в Настройках → AI и модели"))

                if let onClose {
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textSecondary)
                            .frame(width: 28, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                    .fill(Color.white.opacity(0.05))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                            .stroke(MeMeetTheme.border, lineWidth: 1)
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(appState.tr("Close Ask All Meetings", ru: "Закрыть чат по всем созвонам"))
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
        .background(MeMeetTheme.detailBg)
    }

    private var threadSwitcherMenu: some View {
        Menu {
            if store.threads.isEmpty {
                Text(appState.tr("No saved threads yet", ru: "Пока нет сохранённых чатов"))
            } else {
                ForEach(store.threads) { thread in
                    Button {
                        store.selectThread(id: thread.id)
                    } label: {
                        if thread.id == store.selectedThreadId {
                            Label(thread.title, systemImage: "checkmark")
                        } else {
                            Text(thread.title)
                        }
                    }
                }
            }

            Divider()

            Button {
                store.createNewThread()
                isComposerFocused = true
            } label: {
                Label(appState.tr("New Chat", ru: "Новый чат"), systemImage: "square.and.pencil")
            }

            if let activeThread {
                Divider()
                Button(role: .destructive) {
                    store.deleteThread(activeThread)
                } label: {
                    Label(appState.tr("Delete this chat", ru: "Удалить этот чат"), systemImage: "trash")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 11))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                Text(activeThread?.title ?? appState.tr("Threads", ru: "Чаты"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 125, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textMuted)
            }
            .foregroundStyle(MeMeetTheme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(Color.white.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .stroke(MeMeetTheme.border, lineWidth: 1)
                    )
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(appState.tr("Switch conversation thread", ru: "Переключить ветку диалога"))
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 20) {
                    Spacer(minLength: 16)

                    VStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(MeMeetTheme.accentBlue.opacity(0.12))
                                .overlay(
                                    Circle()
                                        .stroke(MeMeetTheme.accentBlue.opacity(0.24), lineWidth: 1)
                                )
                            Image(systemName: "sparkles")
                                .font(.system(size: 22, weight: .medium))
                                .foregroundStyle(MeMeetTheme.accentBlue)
                        }
                        .frame(width: 52, height: 52)

                        Text(appState.tr(
                            "Ask across all your meetings",
                            ru: "Спросите по всем вашим созвонам"
                        ))
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)

                        Text(appState.tr(
                            "Synthesize decisions, open action items, and technical context from every recorded call with clickable source citations.",
                            ru: "Находите принятые решения, открытые задачи и детали обсуждений по всем записям созвонов с кликабельными ссылками на источники."
                        ))
                        .font(.system(size: 12.5))
                        .lineSpacing(3)
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 500)
                    }

                    let columns = [
                        GridItem(.flexible(minimum: 200), spacing: 10),
                        GridItem(.flexible(minimum: 200), spacing: 10)
                    ]

                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(suggestedPrompts) { prompt in
                            SuggestionPromptChip(
                                icon: prompt.icon,
                                iconColor: prompt.iconColor,
                                text: prompt.text
                            ) {
                                sendQuestion(prompt.text)
                            }
                        }
                    }
                    .frame(maxWidth: 660)
                    .padding(.top, 4)

                    if appState.meetings.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 11.5))
                                .foregroundStyle(MeMeetTheme.textMuted)
                            Text(appState.tr(
                                "Record or import a meeting to build your searchable knowledge base.",
                                ru: "Запишите или импортируйте созвон, чтобы наполнить базу знаний."
                            ))
                            .font(.system(size: 11.5))
                            .foregroundStyle(MeMeetTheme.textMuted)
                        }
                        .padding(.top, 4)
                    }

                    Spacer(minLength: 16)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
        }
    }

    // MARK: - Conversation Feed

    private var conversationFeed: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(store.messages) { message in
                        messageRow(message)
                            .id(message.id)
                    }

                    if store.isStreaming {
                        streamingAssistantRow
                            .id("global_chat_streaming")
                    }

                    Color.clear
                        .frame(height: 4)
                        .id("global_chat_bottom")
                }
                .frame(maxWidth: 820, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: store.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.16)) {
                    proxy.scrollTo("global_chat_bottom", anchor: .bottom)
                }
            }
            .onChange(of: store.isStreaming) { _, _ in
                withAnimation(.easeOut(duration: 0.14)) {
                    proxy.scrollTo("global_chat_bottom", anchor: .bottom)
                }
            }
            .onChange(of: store.streamingAssistantText.count) { _, _ in
                proxy.scrollTo("global_chat_bottom", anchor: .bottom)
            }
            .onAppear {
                proxy.scrollTo("global_chat_bottom", anchor: .bottom)
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: GlobalChatMessage) -> some View {
        if message.role == .user {
            HStack(alignment: .top) {
                Spacer(minLength: 64)
                Text(message.text)
                    .font(.system(size: 13))
                    .lineSpacing(3.5)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(MeMeetTheme.accentBlue.opacity(0.9))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 0.8)
                            )
                    )
                    .textSelection(.enabled)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                // Subtle Assistant Header
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                    Text("MeMeet")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(formatChatTimestamp(message.createdAt))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Spacer()
                }

                // Clean Unboxed Dark Markdown Prose
                GlobalChatMarkdownView(markdown: message.text)

                // Clickable Source Meeting Citations
                if !message.citations.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 5) {
                            Image(systemName: "link")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(MeMeetTheme.textMuted)
                            Text(appState.tr("Source meetings", ru: "Источники"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(MeMeetTheme.textMuted)
                        }

                        CitationFlowLayout(horizontalSpacing: 7, verticalSpacing: 7) {
                            ForEach(message.citations, id: \.self) { citation in
                                SourceCitationPill(citation: citation) {
                                    openCitedMeeting(citation)
                                }
                            }
                        }
                    }
                    .padding(.top, 4)
                }

                // Subtle Message Actions
                HStack(spacing: 12) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(message.text, forType: .string)
                        appState.showHUDToast(appState.tr("Response copied", ru: "Ответ скопирован"))
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                            Text(appState.tr("Copy", ru: "Копировать"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(MeMeetTheme.textMuted)
                    }
                    .buttonStyle(.plain)

                    Spacer()
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var streamingAssistantRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                PulsingStreamingDot()
                Text(streamingStatusLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                Spacer()
            }

            if !store.streamingAssistantText.isEmpty {
                GlobalChatMarkdownView(markdown: store.streamingAssistantText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var streamingStatusLabel: String {
        let count = store.lastRetrievedCount
        if count > 0 {
            if appState.appLanguage == .russian {
                return "Стриминг из \(count) \(russianMatchedMeetingsNoun(count))…"
            }
            let noun = count == 1 ? "matched meeting" : "matched meetings"
            return "Streaming from \(count) \(noun)…"
        }
        return appState.tr(
            "Searching meetings (FTS5 + Semantic RAG)…",
            ru: "Поиск по созвонам (FTS5 + Semantic RAG)…"
        )
    }

    // MARK: - Error Banner

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(MeMeetTheme.recordRed)

            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button(appState.tr("AI Settings", ru: "Настройки AI")) {
                appState.selectedSettingsTab = .ai
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button {
                store.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help(appState.tr("Dismiss", ru: "Скрыть"))
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .frame(maxWidth: 820)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(MeMeetTheme.recordRed.opacity(0.13))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(MeMeetTheme.recordRed.opacity(0.32), lineWidth: 1)
                )
        )
    }

    // MARK: - Bottom Pinned Unclipped Composer

    private var composerBar: some View {
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 10) {
                TextField(
                    appState.tr(
                        "Ask anything across all meetings…",
                        ru: "Задайте вопрос по всем созвонам…"
                    ),
                    text: $draft,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(MeMeetTheme.textPrimary)
                .lineLimit(1...5)
                .focused($isComposerFocused)
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.white.opacity(0.04))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(
                                    isComposerFocused ? MeMeetTheme.accentBlue.opacity(0.65) : MeMeetTheme.strongBorder,
                                    lineWidth: 1
                                )
                        )
                )
                .onSubmit {
                    submitDraft()
                }

                if store.isStreaming {
                    Button {
                        store.cancelStreaming()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(
                                Circle()
                                    .fill(MeMeetTheme.recordRed)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(appState.tr("Stop generating", ru: "Остановить генерацию"))
                } else {
                    Button {
                        submitDraft()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(canSend ? .white : MeMeetTheme.textMuted)
                            .frame(width: 36, height: 36)
                            .background(
                                Circle()
                                    .fill(canSend ? MeMeetTheme.accentBlue : Color.white.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help(appState.tr("Send (Enter)", ru: "Отправить (Enter)"))
                }
            }
            .frame(maxWidth: 820)

            HStack {
                Text(appState.tr(
                    "Press Enter to send · Retrieves transcripts & summaries via FTS5 + Semantic RAG",
                    ru: "Enter для отправки · Ищет по транскриптам и резюме через FTS5 + Semantic RAG"
                ))
                .font(.system(size: 10.5))
                .foregroundStyle(MeMeetTheme.textMuted)
                Spacer()
            }
            .frame(maxWidth: 820)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background(MeMeetTheme.detailBg)
    }

    // MARK: - Actions

    private func submitDraft() {
        guard canSend else { return }
        let question = trimmedDraft
        draft = ""
        sendQuestion(question)
    }

    private func sendQuestion(_ question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !store.isStreaming else { return }
        appState.sendGlobalMeetingsQuestion(trimmed)
    }

    private func openCitedMeeting(_ citation: GlobalChatCitation) {
        appState.selectedSection = .meetings
        appState.selectMeeting(id: citation.meetingId)
        appState.showGlobalMeetingsChat = false
        onClose?()
    }

    private func formatChatTimestamp(_ date: Date) -> String {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df.string(from: date)
    }

    private func russianMeetingsNoun(_ count: Int) -> String {
        let mod100 = count % 100
        let mod10 = count % 10
        if mod100 >= 11 && mod100 <= 14 { return "созвонам" }
        if mod10 == 1 { return "созвону" }
        return "созвонам"
    }

    private func russianMatchedMeetingsNoun(_ count: Int) -> String {
        let mod100 = count % 100
        let mod10 = count % 10
        if mod100 >= 11 && mod100 <= 14 { return "найденных созвонов" }
        if mod10 == 1 { return "найденного созвона" }
        return "найденных созвонов"
    }
}

// MARK: - Prompt Suggestion Chip

private struct SuggestionPromptChip: View {
    let icon: String
    let iconColor: Color
    let text: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .fill(iconColor.opacity(0.14))
                    )

                Text(text)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineSpacing(2.5)
                    .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.92))
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isHovering ? MeMeetTheme.textPrimary : MeMeetTheme.textMuted)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isHovering ? MeMeetTheme.elevatedBg.opacity(0.9) : MeMeetTheme.cardBg.opacity(0.75))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(isHovering ? MeMeetTheme.strongBorder : MeMeetTheme.border, lineWidth: 1)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

// MARK: - Clickable Source Meeting Citation Pill

private struct SourceCitationPill: View {
    let citation: GlobalChatCitation
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "video.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.accentBlue)

                Text(citation.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.94))
                    .lineLimit(1)

                if !citation.dateLabel.isEmpty {
                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(MeMeetTheme.textMuted)

                    Text(citation.dateLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .lineLimit(1)
                }

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHovering ? MeMeetTheme.accentBlue : MeMeetTheme.textMuted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovering ? MeMeetTheme.selectedRowBg.opacity(0.75) : MeMeetTheme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(
                                isHovering ? MeMeetTheme.accentBlue.opacity(0.55) : MeMeetTheme.border,
                                lineWidth: 1
                            )
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
        .help("\(citation.title) (\(citation.dateLabel))")
    }
}

// MARK: - Wrapping Flow Layout for Citation Pills

private struct CitationFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let layout = arrange(maxWidth: maxWidth, subviews: subviews)
        return layout.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrange(maxWidth: bounds.width, subviews: subviews)
        for (index, subview) in subviews.enumerated() where index < layout.frames.count {
            let frame = layout.frames[index]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)

        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let itemWidth = maxWidth.isFinite ? min(ideal.width, maxWidth) : ideal.width
            let itemSize = CGSize(width: itemWidth, height: ideal.height)

            if x > 0 && x + itemSize.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }

            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: itemSize))
            x += itemSize.width + horizontalSpacing
            rowHeight = max(rowHeight, itemSize.height)
            usedWidth = max(usedWidth, x - horizontalSpacing)
        }

        let totalHeight = y + rowHeight
        return (CGSize(width: max(0, usedWidth), height: max(0, totalHeight)), frames)
    }
}

// MARK: - Pulsing Streaming Indicator

private struct PulsingStreamingDot: View {
    @State private var isPulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(MeMeetTheme.accentBlue.opacity(0.35))
                .frame(width: 12, height: 12)
                .scaleEffect(isPulsing ? 1.25 : 0.7)
                .opacity(isPulsing ? 0.25 : 0.8)

            Circle()
                .fill(MeMeetTheme.accentBlue)
                .frame(width: 6, height: 6)
        }
        .frame(width: 12, height: 12)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        }
    }
}

// MARK: - Clean Dark Editorial Markdown Renderer (Matches Meeting Chat Style)

private struct GlobalChatMarkdownView: View {
    let markdown: String

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String, isLead: Bool)
        case bullet(id: Int, indent: Int, text: String)
        case checkbox(id: Int, checked: Bool, text: String)
        case numbered(id: Int, number: String, text: String)
        case quote(id: Int, text: String)
        case codeBlock(id: Int, language: String, code: String)
        case divider(id: Int)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .paragraph(let id, _, _),
                 .bullet(let id, _, _),
                 .checkbox(let id, _, _),
                 .numbered(let id, _, _),
                 .quote(let id, _),
                 .codeBlock(let id, _, _),
                 .divider(let id):
                return id
            }
        }
    }

    var body: some View {
        let blocks = parseBlocks(markdown)
        VStack(alignment: .leading, spacing: 9) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let text):
                    headingView(level: level, text: text)

                case .paragraph(_, let text, let isLead):
                    inlineMarkdownText(text)
                        .font(.system(size: isLead ? 13.5 : 13))
                        .lineSpacing(4)
                        .foregroundStyle(isLead ? MeMeetTheme.textPrimary : MeMeetTheme.textPrimary.opacity(0.91))
                        .frame(maxWidth: .infinity, alignment: .leading)

                case .bullet(_, let indent, let text):
                    HStack(alignment: .top, spacing: 9) {
                        Circle()
                            .fill(indent == 0 ? MeMeetTheme.accentBlue.opacity(0.8) : MeMeetTheme.textMuted)
                            .frame(width: indent == 0 ? 5 : 4, height: indent == 0 ? 5 : 4)
                            .padding(.top, 7)
                        inlineMarkdownText(text)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.92))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(indent) * 16 + 2)

                case .checkbox(_, let checked, let text):
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 13))
                            .foregroundStyle(checked ? MeMeetTheme.recordGreen : MeMeetTheme.accentBlue.opacity(0.85))
                            .padding(.top, 2)
                        inlineMarkdownText(text)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(checked ? MeMeetTheme.textSecondary : MeMeetTheme.textPrimary.opacity(0.92))
                            .strikethrough(checked, color: MeMeetTheme.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 2)

                case .numbered(_, let number, let text):
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(number).")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MeMeetTheme.textSecondary)
                            .frame(minWidth: 18, alignment: .trailing)
                            .padding(.top, 0.5)
                        inlineMarkdownText(text)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.92))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                case .quote(_, let text):
                    HStack(alignment: .top, spacing: 10) {
                        Capsule()
                            .fill(MeMeetTheme.accentBlue.opacity(0.55))
                            .frame(width: 2.5)
                        inlineMarkdownText(text)
                            .font(.system(size: 12.5))
                            .lineSpacing(3)
                            .foregroundStyle(MeMeetTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)

                case .codeBlock(_, let language, let code):
                    VStack(alignment: .leading, spacing: 0) {
                        if !language.isEmpty {
                            Text(language)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MeMeetTheme.textMuted)
                                .padding(.horizontal, 12)
                                .padding(.top, 8)
                                .padding(.bottom, 4)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.92))
                                .padding(.horizontal, 12)
                                .padding(.vertical, language.isEmpty ? 10 : 8)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(MeMeetTheme.cardBg)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(MeMeetTheme.border, lineWidth: 1)
                            )
                    )

                case .divider:
                    Rectangle()
                        .fill(MeMeetTheme.border)
                        .frame(height: 1)
                        .padding(.vertical, 4)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func headingView(level: Int, text: String) -> some View {
        let icon = sectionIcon(for: text)
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(icon.color)
            }
            inlineMarkdownText(text)
                .font(.system(size: level <= 2 ? 14.5 : 13.5, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary)
        }
        .padding(.top, 8)
        .padding(.bottom, 1)
    }

    private func sectionIcon(for title: String) -> (name: String, color: Color)? {
        let low = title.lowercased()
        if low.contains("action") || low.contains("next step") || low.contains("задач") || low.contains("шаг") {
            return ("checklist", MeMeetTheme.recordGreen)
        }
        if low.contains("decision") || low.contains("решен") || low.contains("итог") || low.contains("milestone") {
            return ("checkmark.seal.fill", MeMeetTheme.accentBlue)
        }
        if low.contains("risk") || low.contains("question") || low.contains("вопрос") || low.contains("риск") {
            return ("questionmark.circle", MeMeetTheme.warningAmber)
        }
        return nil
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        if let attr = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(raw)
    }

    private func parseBlocks(_ text: String) -> [Block] {
        var result: [Block] = []
        var nextId = 0
        var seenHeading = false
        var paragraphLines: [String] = []
        var inCodeFence = false
        var codeFenceLang = ""
        var codeLines: [String] = []

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            let joined = paragraphLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.paragraph(id: nextId, text: joined, isLead: !seenHeading))
                nextId += 1
            }
            paragraphLines.removeAll()
        }

        func flushCodeBlock() {
            let body = codeLines.joined(separator: "\n")
            result.append(.codeBlock(id: nextId, language: codeFenceLang, code: body))
            nextId += 1
            codeFenceLang = ""
            codeLines.removeAll()
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inCodeFence {
                    flushCodeBlock()
                    inCodeFence = false
                } else {
                    flushParagraph()
                    inCodeFence = true
                    codeFenceLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
                continue
            }

            if inCodeFence {
                codeLines.append(rawLine)
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                result.append(.divider(id: nextId))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix { $0 == "#" }.count
                let after = trimmed.dropFirst(hashes)
                if hashes >= 1 && hashes <= 4 && after.first == " " {
                    flushParagraph()
                    seenHeading = true
                    let title = after.trimmingCharacters(in: .whitespaces)
                    result.append(.heading(id: nextId, level: hashes, text: title))
                    nextId += 1
                    continue
                }
            }

            if trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("* [ ] ") {
                flushParagraph()
                result.append(.checkbox(id: nextId, checked: false, text: String(trimmed.dropFirst(6))))
                nextId += 1
                continue
            }
            if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ")
                || trimmed.hasPrefix("* [x] ") || trimmed.hasPrefix("* [X] ") {
                flushParagraph()
                result.append(.checkbox(id: nextId, checked: true, text: String(trimmed.dropFirst(6))))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                let leadingSpaces = rawLine.prefix { $0 == " " || $0 == "\t" }.count
                let indent = min(2, leadingSpaces / 2)
                result.append(.bullet(id: nextId, indent: indent, text: String(trimmed.dropFirst(2))))
                nextId += 1
                continue
            }

            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed[..<dotIdx].allSatisfy(\.isNumber) {
                let afterDot = trimmed.index(after: dotIdx)
                if afterDot < trimmed.endIndex && trimmed[afterDot] == " " {
                    flushParagraph()
                    let num = String(trimmed[..<dotIdx])
                    let body = String(trimmed[trimmed.index(after: afterDot)...])
                    result.append(.numbered(id: nextId, number: num, text: body))
                    nextId += 1
                    continue
                }
            }

            if trimmed.hasPrefix("> ") {
                flushParagraph()
                result.append(.quote(id: nextId, text: String(trimmed.dropFirst(2))))
                nextId += 1
                continue
            }

            paragraphLines.append(trimmed)
        }

        if inCodeFence {
            flushCodeBlock()
        }
        flushParagraph()
        return result
    }
}
