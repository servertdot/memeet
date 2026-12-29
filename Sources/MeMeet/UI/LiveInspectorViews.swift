import SwiftUI
import MeMeetCore

// MARK: - Learned Action Aliases Section

struct LearnedActionAliasesSection: View {
    let aliases: [LearnedActionAlias]
    let isRussian: Bool
    let onDelete: (LearnedActionAlias) -> Void
    let onClearAll: () -> Void

    init(
        aliases: [LearnedActionAlias],
        isRussian: Bool,
        onDelete: @escaping (LearnedActionAlias) -> Void,
        onClearAll: @escaping () -> Void
    ) {
        self.aliases = aliases
        self.isRussian = isRussian
        self.onDelete = onDelete
        self.onClearAll = onClearAll
    }

    private func tr(_ en: String, ru: String) -> String {
        isRussian ? ru : en
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            VStack(spacing: 0) {
                if aliases.isEmpty {
                    emptyState
                } else if aliases.count > 6 {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            aliasRows
                        }
                    }
                    .frame(height: 260)
                } else {
                    VStack(spacing: 0) {
                        aliasRows
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hex: 0x1F2024))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(MeMeetTheme.border)
                    )
            )
        }
    }

    private var headerBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(MeMeetTheme.textSecondary)

            Text(tr("Learned Action Aliases", ru: "Запомненные голосовые команды"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.9))

            if !aliases.isEmpty {
                Text("\(aliases.count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(MeMeetTheme.textMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.white.opacity(0.06)))
            }

            Spacer()

            if !aliases.isEmpty {
                Button(action: onClearAll) {
                    Text(tr("Clear all", ru: "Очистить все"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MeMeetTheme.recordRed.opacity(0.85))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(MeMeetTheme.recordRed.opacity(0.1))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(MeMeetTheme.recordRed.opacity(0.22))
                                )
                        )
                }
                .buttonStyle(.plain)
                .help(tr("Delete all learned action aliases", ru: "Удалить все запомненные команды"))
            }
        }
    }

    private var emptyState: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 14))
                .foregroundStyle(MeMeetTheme.textMuted)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("No learned aliases yet", ru: "Запомненных команд пока нет"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                Text(tr(
                    "When you confirm a partial match in Live Mode, MeMeet remembers it so next time it executes immediately.",
                    ru: "Когда вы подтверждаете вариант в Live-режиме, MeMeet запоминает его и в следующий раз выполняет сразу."
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(MeMeetTheme.textMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var aliasRows: some View {
        ForEach(Array(aliases.enumerated()), id: \.element.id) { index, alias in
            if index > 0 {
                Divider().overlay(MeMeetTheme.border)
            }
            aliasRow(alias)
        }
    }

    private func aliasRow(_ alias: LearnedActionAlias) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(alias.query)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Image(systemName: "arrow.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textMuted)

                    Text(alias.targetTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                HStack(spacing: 6) {
                    toolBadge(for: alias.tool)
                    scopeBadge(for: alias.appBundleId)

                    if let path = alias.targetPath,
                       !path.isEmpty,
                       path.caseInsensitiveCompare(alias.targetTitle) != .orderedSame {
                        Text(path)
                            .font(.system(size: 10.5))
                            .foregroundStyle(MeMeetTheme.textMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Spacer(minLength: 8)

            Text("×\(alias.confirmCount)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(MeMeetTheme.waveformGreen.opacity(0.9))
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(MeMeetTheme.waveformGreen.opacity(0.1))
                        .overlay(Capsule().stroke(MeMeetTheme.waveformGreen.opacity(0.22)))
                )

            Button {
                onDelete(alias)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MeMeetTheme.textMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tr("Delete alias", ru: "Удалить правило"))
        }
        .padding(.vertical, 9)
    }

    private func toolBadge(for tool: String) -> some View {
        let info = LiveInspectorStyle.toolBadge(for: tool, isRussian: isRussian)
        return HStack(spacing: 4) {
            Image(systemName: info.icon)
                .font(.system(size: 9.5, weight: .medium))
            Text(info.label)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(info.color)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(info.color.opacity(0.13))
                .overlay(Capsule().stroke(info.color.opacity(0.28)))
        )
    }

    private func scopeBadge(for appBundleId: String?) -> some View {
        let isGlobal = appBundleId == nil || appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
        let label = isGlobal
            ? tr("Global", ru: "Глобально")
            : LiveInspectorStyle.displayAppName(fromBundleId: appBundleId ?? "")
        return HStack(spacing: 3.5) {
            Image(systemName: isGlobal ? "globe" : "app")
                .font(.system(size: 9, weight: .medium))
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(MeMeetTheme.textSecondary)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.06))
                .overlay(Capsule().stroke(MeMeetTheme.border))
        )
    }
}

// MARK: - Live Command Inspector Section

struct LiveCommandInspectorSection: View {
    let entries: [LiveCommandLogEntry]
    let isRussian: Bool
    let onClear: () -> Void
    let onCopyDiagnostics: () -> Void

    @State private var expandedEntryIds: Set<UUID> = []
    @State private var didCopyDiagnostics: Bool = false

    init(
        entries: [LiveCommandLogEntry],
        isRussian: Bool,
        onClear: @escaping () -> Void,
        onCopyDiagnostics: @escaping () -> Void
    ) {
        self.entries = entries
        self.isRussian = isRussian
        self.onClear = onClear
        self.onCopyDiagnostics = onCopyDiagnostics
    }

    private var visibleEntries: [LiveCommandLogEntry] {
        Array(entries.prefix(30))
    }

    private func tr(_ en: String, ru: String) -> String {
        isRussian ? ru : en
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            VStack(spacing: 0) {
                if visibleEntries.isEmpty {
                    emptyState
                } else if visibleEntries.count > 4 {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            commandRows
                        }
                    }
                    .frame(height: 340)
                } else {
                    VStack(spacing: 0) {
                        commandRows
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hex: 0x1F2024))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(MeMeetTheme.border)
                    )
            )
        }
    }

    private var headerBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(MeMeetTheme.textSecondary)

            Text(tr("Live Command Inspector", ru: "Инспектор Live-команд"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.9))

            if !visibleEntries.isEmpty {
                Text("\(visibleEntries.count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(MeMeetTheme.textMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.white.opacity(0.06)))
            }

            Spacer()

            Button {
                onCopyDiagnostics()
                didCopyDiagnostics = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    didCopyDiagnostics = false
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: didCopyDiagnostics ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(didCopyDiagnostics
                        ? tr("Copied", ru: "Скопировано")
                        : tr("Copy diagnostics", ru: "Копировать лог"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(didCopyDiagnostics ? MeMeetTheme.recordGreen : MeMeetTheme.textSecondary)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(didCopyDiagnostics ? MeMeetTheme.recordGreen.opacity(0.4) : MeMeetTheme.border)
                        )
                )
            }
            .buttonStyle(.plain)
            .help(tr("Copy recent Live Mode diagnostics to clipboard", ru: "Скопировать диагностику Live-режима в буфер обмена"))

            if !visibleEntries.isEmpty {
                Button(action: onClear) {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5))
                        Text(tr("Clear", ru: "Очистить"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.04))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(MeMeetTheme.border)
                            )
                    )
                }
                .buttonStyle(.plain)
                .help(tr("Clear command history log", ru: "Очистить журнал команд"))
            }
        }
    }

    private var emptyState: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .font(.system(size: 14))
                .foregroundStyle(MeMeetTheme.textMuted)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("No Live Mode commands recorded yet", ru: "Команд Live-режима пока нет"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                Text(tr(
                    "Shows the last 30 commands with router layer, latency, ASR corrections, outcome, and captured UI labels.",
                    ru: "Показывает последние 30 команд: слой маршрутизации, задержку, правки ASR, результат и захваченные UI-элементы."
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(MeMeetTheme.textMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var commandRows: some View {
        ForEach(Array(visibleEntries.enumerated()), id: \.element.id) { index, entry in
            if index > 0 {
                Divider().overlay(MeMeetTheme.border)
            }
            inspectorRow(entry)
        }
    }

    private func inspectorRow(_ entry: LiveCommandLogEntry) -> some View {
        let isExpanded = expandedEntryIds.contains(entry.id)
        let hasCorrection = !entry.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !entry.correctedCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && entry.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(entry.correctedCommand.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame

        return VStack(alignment: .leading, spacing: 6) {
            // Top metadata bar: status icon, timestamp, router layer pill, app name, latency
            HStack(spacing: 7) {
                Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(entry.succeeded ? MeMeetTheme.recordGreen : MeMeetTheme.recordRed)

                Text(LiveInspectorStyle.timestampFormatter.string(from: entry.timestamp))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(MeMeetTheme.textMuted)

                routerLayerPill(entry.routerLayer)

                if !entry.appName.isEmpty {
                    Text(entry.appName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 6)

                if let usage = entry.llmUsage {
                    tokenUsageBadge(usage)
                }

                latencyBadge(entry.latencyMs)
            }

            // Raw vs corrected transcript
            VStack(alignment: .leading, spacing: 2.5) {
                if hasCorrection {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(entry.rawTranscript)
                            .font(.system(size: 11.5))
                            .foregroundStyle(MeMeetTheme.textMuted)
                            .strikethrough(true, color: MeMeetTheme.textMuted.opacity(0.6))
                            .lineLimit(2)

                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textMuted)

                        Text(entry.correctedCommand)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textPrimary)
                            .lineLimit(2)
                    }
                } else {
                    let displayText = entry.correctedCommand.isEmpty ? entry.rawTranscript : entry.correctedCommand
                    Text(displayText.isEmpty ? "—" : displayText)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .lineLimit(2)
                }
            }

            // Matched tool, summary & outcome
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let tool = entry.matchedTool, !tool.isEmpty {
                    Text(tool)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(MeMeetTheme.accentBlue.opacity(0.12))
                        )
                }

                if !entry.matchedSummary.isEmpty {
                    Text(entry.matchedSummary)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if !entry.outcome.isEmpty && entry.outcome != entry.matchedSummary {
                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(entry.outcome)
                        .font(.system(size: 11))
                        .foregroundStyle(entry.succeeded ? MeMeetTheme.textMuted : MeMeetTheme.recordRed.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 0)
            }

            // Collapsible UI snapshot disclosure
            if entry.uiElementsCount > 0 || !entry.uiSampleLabels.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            if isExpanded {
                                expandedEntryIds.remove(entry.id)
                            } else {
                                expandedEntryIds.insert(entry.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .foregroundStyle(MeMeetTheme.textMuted)

                            Image(systemName: "macwindow.on.rectangle")
                                .font(.system(size: 10))
                                .foregroundStyle(MeMeetTheme.textMuted)

                            Text(tr(
                                "UI context: \(entry.uiElementsCount) elements",
                                ru: "UI-контекст: \(entry.uiElementsCount) элем."
                            ))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(MeMeetTheme.textMuted)

                            if !entry.uiSampleLabels.isEmpty {
                                Text("(\(entry.uiSampleLabels.count) \(tr("samples", ru: "примеров")))")
                                    .font(.system(size: 10))
                                    .foregroundStyle(MeMeetTheme.textMuted.opacity(0.8))
                            }

                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if isExpanded {
                        if entry.uiSampleLabels.isEmpty {
                            Text(tr("No sample labels captured", ru: "Примеры меток не захвачены"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(MeMeetTheme.textMuted)
                                .padding(.leading, 14)
                        } else {
                            InspectorFlowChipsLayout(spacing: 5, rowSpacing: 5) {
                                ForEach(Array(entry.uiSampleLabels.enumerated()), id: \.offset) { _, label in
                                    Text(label)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(MeMeetTheme.textSecondary)
                                        .lineLimit(1)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(
                                            Capsule()
                                                .fill(Color.white.opacity(0.05))
                                                .overlay(Capsule().stroke(MeMeetTheme.border))
                                        )
                                }
                            }
                            .padding(.leading, 14)
                            .padding(.bottom, 2)
                        }
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.vertical, 10)
    }

    private func tokenUsageBadge(_ usage: LLMUsageStats) -> some View {
        let inStr = usage.inputTokens >= 1000
            ? String(format: "%.1fk", Double(usage.inputTokens) / 1000.0)
            : "\(usage.inputTokens)"
        let outStr = "\(usage.outputTokens)"
        let pct = usage.inputTokens > 0
            ? Int((Double(usage.cachedInputTokens) / Double(usage.inputTokens) * 100.0).rounded())
            : 0
        let label = pct > 0 ? "\(inStr)→\(outStr) · \(pct)%⚡" : "\(inStr)→\(outStr)"
        return Text(label)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(pct > 0 ? MeMeetTheme.waveformGreen.opacity(0.85) : MeMeetTheme.textMuted)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.white.opacity(0.05)))
            .help(tr(
                "LLM tokens: \(usage.inputTokens) in / \(usage.outputTokens) out (cached: \(usage.cachedInputTokens))",
                ru: "Токены LLM: \(usage.inputTokens) вход / \(usage.outputTokens) выход (кэш: \(usage.cachedInputTokens))"
            ))
    }

    private func routerLayerPill(_ layer: String) -> some View {
        let color = LiveInspectorStyle.routerLayerColor(layer)
        return Text(layer.isEmpty ? "—" : layer)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(color.opacity(0.14))
                    .overlay(Capsule().stroke(color.opacity(0.32)))
            )
    }

    private func latencyBadge(_ latencyMs: Int) -> some View {
        let color: Color = latencyMs >= 800
            ? MeMeetTheme.warningAmber
            : (latencyMs <= 120 ? MeMeetTheme.recordGreen.opacity(0.9) : MeMeetTheme.textMuted)
        return Text("\(latencyMs) ms")
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.045))
                    .overlay(Capsule().stroke(MeMeetTheme.border))
            )
    }
}

// MARK: - Styling & Formatting Helpers

@MainActor
private enum LiveInspectorStyle {
    static let timestampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    static func routerLayerColor(_ layer: String) -> Color {
        switch layer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "fastnav":
            return MeMeetTheme.recordGreen
        case "media":
            return Color(hex: 0x10B981)
        case "alias":
            return Color(hex: 0x14B8A6)
        case "app":
            return MeMeetTheme.accentBlue
        case "window":
            return Color(hex: 0x38BDF8)
        case "search":
            return Color(hex: 0x22C55E)
        case "coreml":
            return Color(hex: 0x8B5CF6)
        case "partial":
            return MeMeetTheme.warningAmber
        case "deepax":
            return Color(hex: 0xF59E0B)
        case "llm":
            return Color(hex: 0xEC4899)
        default:
            return MeMeetTheme.textSecondary
        }
    }

    static func toolBadge(for tool: String, isRussian: Bool) -> (label: String, icon: String, color: Color) {
        switch tool {
        case "open_app":
            return (isRussian ? "Приложение" : "App", "app.badge", MeMeetTheme.accentBlue)
        case "click_ui_element":
            return (isRussian ? "Элемент UI" : "Click UI", "cursorarrow.click.2", Color(hex: 0x14B8A6))
        case "trigger_menu_item":
            return (isRussian ? "Меню" : "Menu", "menubar.rectangle", Color(hex: 0xA855F7))
        case "run_shortcut":
            return (isRussian ? "Шорткат" : "Shortcut", "bolt.fill", MeMeetTheme.warningAmber)
        case "focus_window":
            return (isRussian ? "Окно" : "Window", "macwindow", Color(hex: 0x38BDF8))
        case "switch_browser_tab":
            return (isRussian ? "Вкладка" : "Tab", "rectangle.stack", Color(hex: 0x38BDF8))
        case "in_app_search":
            return (isRussian ? "Поиск" : "Search", "magnifyingglass", MeMeetTheme.recordGreen)
        case "media_control":
            return (isRussian ? "Медиа" : "Media", "playpause.fill", Color(hex: 0x10B981))
        case "adjust_volume", "set_volume", "toggle_mute":
            return (isRussian ? "Звук" : "Audio", "speaker.wave.2", Color(hex: 0x10B981))
        default:
            return (tool, "sparkles", MeMeetTheme.textSecondary)
        }
    }

    static func displayAppName(fromBundleId bundleId: String) -> String {
        let parts = bundleId
            .split(separator: ".")
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return bundleId }

        let genericTails: Set<String> = ["client", "app", "desktop", "macos", "mac", "electron", "helper", "main"]
        let chosen: String
        if parts.count >= 2, let last = parts.last, genericTails.contains(last.lowercased()) {
            chosen = parts[parts.count - 2]
        } else {
            chosen = parts.last ?? bundleId
        }

        if chosen == chosen.lowercased(), let first = chosen.first {
            return first.uppercased() + chosen.dropFirst()
        }
        return chosen
    }
}

// MARK: - Wrapping Chip Layout (macOS 14+ SwiftUI Layout)

private struct InspectorFlowChipsLayout: Layout {
    var spacing: CGFloat = 6
    var rowSpacing: CGFloat = 6

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + rowSpacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, currentX + size.width)
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(
            width: maxWidth.isFinite ? min(maxWidth, usedWidth) : usedWidth,
            height: currentY + rowHeight
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let rawSize = subview.sizeThatFits(.unspecified)
            let clampedWidth = bounds.width > 0 ? min(rawSize.width, bounds.width) : rawSize.width
            let size = CGSize(width: clampedWidth, height: rawSize.height)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + rowSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
