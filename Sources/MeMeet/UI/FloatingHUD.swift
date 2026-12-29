import SwiftUI
import AppKit
import os
import MeMeetCore

/// Thread-safe, zero-SwiftUI-invalidation signal buffer feeding the VSync 120 FPS waveform Canvas.
final class WaveformSignalBuffer: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: Array(repeating: Float(0.04), count: 9))
    private let immediateFlag = OSAllocatedUnfairLock(initialState: false)

    func update(_ bars: [Float]) {
        guard bars.count == 9 else { return }
        lock.withLock { $0 = bars }
        immediateFlag.withLock { $0 = false }
    }

    func setImmediate(_ bars: [Float]) {
        guard bars.count == 9 else { return }
        lock.withLock { $0 = bars }
        immediateFlag.withLock { $0 = true }
    }

    func snapshot() -> (bars: [Float], immediate: Bool) {
        let b = lock.withLock { $0 }
        let imm = immediateFlag.withLock { $0 }
        return (b, imm)
    }
}

/// Manages the ultra-compact bottom-center floating dictation pill HUD and Voice Command result card (non-activating NSPanel).
@MainActor
final class FloatingHUDController {
    private var panel: NSPanel?
    private weak var appState: AppState?

    private static let compactWidth: CGFloat = 420
    private static let compactHeight: CGFloat = 136
    private static let cardWidth: CGFloat = 440
    private static let cardHeight: CGFloat = 360

    private var isCardExpanded = false

    func attach(appState: AppState) {
        self.appState = appState
    }

    func show() {
        isCardExpanded = false
        ensurePanel()
        reposition(width: Self.compactWidth, height: Self.compactHeight)
        panel?.orderFrontRegardless()
    }

    func showCard() {
        isCardExpanded = true
        ensurePanel()
        reposition(width: Self.cardWidth, height: Self.cardHeight)
        panel?.orderFrontRegardless()
    }

    func restoreCompactSize() {
        guard isCardExpanded else { return }
        isCardExpanded = false
        reposition(width: Self.compactWidth, height: Self.compactHeight)
    }

    func showToastTemporarily() {
        isCardExpanded = false
        ensurePanel()
        reposition(width: Self.compactWidth, height: Self.compactHeight)
        panel?.orderFrontRegardless()
    }

    func hide() {
        isCardExpanded = false
        panel?.orderOut(nil)
    }

    private func ensurePanel() {
        guard panel == nil, let appState else { return }
        let hosting = NSHostingView(rootView: FloatingHUDView(appState: appState))
        hosting.frame = NSRect(x: 0, y: 0, width: Self.compactWidth, height: Self.compactHeight)

        let p = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.contentView = hosting
        self.panel = p
    }

    private func reposition(width: CGFloat, height: CGFloat) {
        guard let panel else { return }
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let x = visible.midX - width / 2.0
        let y = visible.minY + 14
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}

struct FloatingHUDView: View {
    @ObservedObject var appState: AppState

    private var isVoiceCommand: Bool {
        appState.activeDictationIntent == .voiceCommand
    }

    var body: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 0)

            // Action Confirmation Card (Step 3 + Multi-Step Checkpoint)
            if let plan = appState.pendingVoiceAction, appState.dictationPhase == .idle {
                actionConfirmationCardView(plan)
                    .transition(.opacity.combined(with: .move(edge: .bottom)).combined(with: .scale(scale: 0.96)))
            }

            // Live Multi-Step Agent Progress Pill (hidden when Live Mode is active because liveActionPillView shows step/status + Stop)
            if let progress = appState.activeAgentProgress,
               appState.pendingVoiceAction == nil,
               appState.dictationPhase == .idle,
               !appState.isLiveActionActive {
                agentProgressPillView(progress)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }

            // Expandable Voice Command Answer Card (shown when no editable field is focused, e.g. Q&A or read-only reply draft; stays visible in Live Mode)
            if let card = appState.voiceCommandCard,
               appState.pendingVoiceAction == nil,
               appState.activeAgentProgress == nil,
               appState.dictationPhase == .idle {
                voiceCommandCardView(card)
                    .transition(.opacity.combined(with: .move(edge: .bottom)).combined(with: .scale(scale: 0.96)))
            }

            // Compact toast pill above the bottom pill (also visible above the LIVE pill in Live Mode)
            if let toast = appState.hudToast,
               appState.dictationPhase == .idle,
               appState.voiceCommandCard == nil,
               appState.pendingVoiceAction == nil,
               appState.activeAgentProgress == nil {
                toastPillView(toast)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }

            // Compact live streaming caption above the pill when speaking (Dictation or Live Action Mode)
            if appState.dictationPhase != .idle && appState.showLiveCaptionAboveHUD && !appState.liveDisplayText.isEmpty {
                liveCaptionView
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if appState.isLiveActionActive && appState.showLiveCaptionAboveHUD && !appState.liveDisplayText.isEmpty && appState.pendingVoiceAction == nil {
                liveCaptionView
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if appState.dictationPhase == .recording && isVoiceCommand && appState.voiceCommandSelectionChars > 0 {
                selectionContextChip
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // Bottom floating pill: Live Action Mode pill (always visible while Live is on) or Dictation/Voice Command pill
            if appState.isLiveActionActive {
                liveActionPillView
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            } else if appState.dictationPhase != .idle {
                recordingPillView
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.spring(response: 0.22, dampingFraction: 0.86), value: appState.dictationPhase)
        .animation(.spring(response: 0.20, dampingFraction: 0.86), value: appState.isMicConnecting)
        .animation(.spring(response: 0.22, dampingFraction: 0.86), value: appState.liveActionPhase)
        .animation(.easeOut(duration: 0.16), value: appState.liveActionHistory.last?.id)
        .animation(.easeOut(duration: 0.14), value: appState.liveDisplayText.isEmpty)
        .animation(.easeOut(duration: 0.16), value: appState.hudToast)
        .animation(.spring(response: 0.24, dampingFraction: 0.88), value: appState.voiceCommandCard)
        .animation(.spring(response: 0.24, dampingFraction: 0.88), value: appState.pendingVoiceAction)
        .animation(.spring(response: 0.22, dampingFraction: 0.88), value: appState.activeAgentProgress)
    }

    private func agentProgressPillView(_ progress: AgentProgressState) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
                .tint(MeMeetTheme.accentBlue)

            Text("\(progress.currentStep)/\(progress.maxSteps)")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(MeMeetTheme.accentBlue)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(MeMeetTheme.accentBlue.opacity(0.16)))

            Text(progress.statusText)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)

            Button {
                appState.cancelActiveAgent()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .frame(width: 17, height: 17)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .help(appState.tr("Stop agent (Esc)", ru: "Остановить агента (Esc)"))
        }
        .padding(.leading, 11)
        .padding(.trailing, 7)
        .padding(.vertical, 6)
        .frame(maxWidth: 360)
        .background(Capsule().fill(Color(hex: 0x1A1B1E, opacity: 0.96)))
        .overlay(Capsule().stroke(MeMeetTheme.accentBlue.opacity(0.42), lineWidth: 1))
        .compositingGroup()
        .shadow(color: .black.opacity(0.5), radius: 14, y: 5)
    }

    private func actionConfirmationCardView(_ plan: VoiceActionPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: plan.iconName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.accentBlue)
                Text(plan.displayBadge)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.accentBlue)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(MeMeetTheme.accentBlue.opacity(0.15)))
                if let progress = appState.activeAgentProgress {
                    Text(appState.tr("Step \(progress.currentStep)/\(progress.maxSteps)", ru: "Шаг \(progress.currentStep)/\(progress.maxSteps)"))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.7))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                if plan.partialMatch != nil {
                    HStack(spacing: 3) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(appState.tr("Partial match", ru: "По вхождению"))
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(MeMeetTheme.warningAmber)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(MeMeetTheme.warningAmber.opacity(0.15)))
                }
                if appState.lastVoiceActionWasOffline {
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(appState.tr("Local ANE", ru: "Локально"))
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(MeMeetTheme.waveformGreen)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(MeMeetTheme.waveformGreen.opacity(0.14)))
                }
                Spacer(minLength: 8)
                Button {
                    appState.cancelPendingVoiceAction()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.55))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .disabled(appState.isExecutingVoiceAction)
                .help(appState.tr("Cancel (Esc)", ru: "Отменить (Esc)"))
            }

            Text(plan.summary)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.95))
                .lineLimit(3)

            if let partial = plan.partialMatch {
                Text(appState.tr(
                    "Closest match for \"\(partial.query)\"",
                    ru: "Найдено по запросу «\(partial.query)»"
                ))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.58))
                .lineLimit(1)
                .truncationMode(.tail)
            }

            if let steps = appState.activeAgentProgress?.completedSteps, !steps.isEmpty {
                let trail = steps.suffix(3).map { "✓ \($0.summary)" }.joined(separator: "  ·  ")
                Text(trail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MeMeetTheme.waveformGreen.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.head)
            }

            if let alternatives = plan.partialMatch?.alternatives, alternatives.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(alternatives.enumerated()), id: \.element.id) { idx, candidate in
                        Button {
                            appState.selectPendingVoiceActionOption(at: idx)
                        } label: {
                            HStack(spacing: 7) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(idx == 0 ? MeMeetTheme.accentBlue : Color.white.opacity(0.65))
                                    .frame(width: 17, height: 17)
                                    .background(
                                        Circle().fill(
                                            idx == 0
                                                ? MeMeetTheme.accentBlue.opacity(0.20)
                                                : Color.white.opacity(0.08)
                                        )
                                    )
                                Text(candidate.title)
                                    .font(.system(size: 11.5, weight: idx == 0 ? .semibold : .medium))
                                    .foregroundStyle(Color.white.opacity(idx == 0 ? 0.94 : 0.80))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 6)
                                if let sub = candidate.subtitle, !sub.isEmpty {
                                    Text(sub)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Color.white.opacity(0.42))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(idx == 0 ? MeMeetTheme.accentBlue.opacity(0.11) : Color.white.opacity(0.04))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .stroke(
                                                idx == 0 ? MeMeetTheme.accentBlue.opacity(0.32) : Color.white.opacity(0.08),
                                                lineWidth: 1
                                            )
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(appState.isExecutingVoiceAction)
                    }
                }
            } else if !plan.argumentPreviews.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.argumentPreviews) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Text("\(item.key):")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.48))
                            Text(item.value)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.white.opacity(0.84))
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.04))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
                )
            }

            if appState.isLiveActionActive && !appState.isExecutingVoiceAction {
                let hasMultipleOptions = (plan.partialMatch?.alternatives.count ?? 0) > 1
                HStack(spacing: 6) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.recordRed)
                    Text(hasMultipleOptions
                         ? appState.tr(
                            "Say \"Yes\", \"Second\", or a word from the name — or click",
                            ru: "Скажите «Да», «Второй» или слово из названия — или выберите мышью"
                         )
                         : appState.tr(
                            "Say \"Yes / Run\" or \"No / Cancel\" — or click below",
                            ru: "Скажите «Да / Выполняй» или «Нет / Отмена» — или нажмите мышью"
                         ))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(MeMeetTheme.recordRed.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(MeMeetTheme.recordRed.opacity(0.24), lineWidth: 1)
                        )
                )
            }

            HStack(spacing: 8) {
                Button {
                    appState.confirmPendingVoiceAction()
                } label: {
                    HStack(spacing: 6) {
                        if appState.isExecutingVoiceAction {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        Text(appState.isExecutingVoiceAction
                             ? appState.tr("Running…", ru: "Выполняю…")
                             : appState.tr("Run Action", ru: "Выполнить"))
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5.5)
                    .background(Capsule().fill(MeMeetTheme.accentBlue))
                }
                .buttonStyle(.plain)
                .disabled(appState.isExecutingVoiceAction)

                Button {
                    appState.cancelPendingVoiceAction()
                } label: {
                    Text(appState.tr("Cancel", ru: "Отмена"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.7))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(Capsule().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .disabled(appState.isExecutingVoiceAction)

                if appState.smartFallbackRawText != nil {
                    Button {
                        appState.pasteSmartCommandAsText()
                    } label: {
                        Text(appState.tr("Paste as text", ru: "Как текст"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.78))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5.5)
                            .background(
                                Capsule()
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.isExecutingVoiceAction)
                    .help(appState.tr("Insert original speech as plain dictation and remember", ru: "Вставить исходную речь как обычную диктовку и запомнить"))
                }

                Spacer()

                Text("Esc")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.35))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 420)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(hex: 0x1A1B1E, opacity: 0.97))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(MeMeetTheme.accentBlue.opacity(0.4), lineWidth: 1)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.55), radius: 20, y: 8)
    }

    private var selectionContextChip: some View {
        HStack(spacing: 5) {
            Image(systemName: "sparkles")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(MeMeetTheme.accentBlue)
            Text(appState.tr(
                "Selection captured (\(appState.voiceCommandSelectionChars) chars) · Speak command",
                ru: "Выделение захвачено (\(appState.voiceCommandSelectionChars) симв.) · Скажите команду"
            ))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.82))
            .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4.5)
        .background(Capsule().fill(Color(hex: 0x1A1B1E, opacity: 0.94)))
        .overlay(Capsule().stroke(MeMeetTheme.accentBlue.opacity(0.32), lineWidth: 1))
        .compositingGroup()
        .shadow(color: .black.opacity(0.38), radius: 10, y: 3)
    }

    private func voiceCommandCardView(_ card: VoiceCommandResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header: command label + close button
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.accentBlue)
                Text(card.commandText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.74))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Button {
                    appState.dismissVoiceCommandCard()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.55))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help(appState.tr("Dismiss (Esc)", ru: "Закрыть (Esc)"))
            }

            // Optional meeting source chips
            if !card.referencedMeetings.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(card.referencedMeetings, id: \.self) { title in
                            HStack(spacing: 4) {
                                Image(systemName: "person.2.wave.2")
                                    .font(.system(size: 9, weight: .semibold))
                                Text(title)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(MeMeetTheme.accentBlue.opacity(0.95))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule()
                                    .fill(MeMeetTheme.accentBlue.opacity(0.14))
                                    .overlay(Capsule().stroke(MeMeetTheme.accentBlue.opacity(0.28), lineWidth: 1))
                            )
                        }
                    }
                }
            }

            // Scrollable selectable response body
            ScrollView {
                Text(card.outputText)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.94))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .lineSpacing(2.5)
            }
            .frame(maxHeight: 155)

            // Footer: Copy status + quick hint
            HStack(spacing: 8) {
                Button {
                    appState.copyVoiceCommandCard()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: appState.voiceCommandCardCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(appState.voiceCommandCardCopied
                             ? appState.tr("Copied to clipboard", ru: "Скопировано в буфер")
                             : appState.tr("Copy", ru: "Копировать"))
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(appState.voiceCommandCardCopied ? MeMeetTheme.waveformGreen : Color.white.opacity(0.9))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.08))
                            .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)

                if appState.smartFallbackRawText != nil {
                    Button {
                        appState.pasteSmartCommandAsText()
                    } label: {
                        Text(appState.tr("Paste as text", ru: "Как текст"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.78))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(
                                Capsule()
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                            )
                    }
                    .buttonStyle(.plain)
                    .help(appState.tr("Insert original speech as plain dictation and remember", ru: "Вставить исходную речь как обычную диктовку и запомнить"))
                }

                Spacer()

                Text(appState.tr("⌘V to paste · Esc to close", ru: "⌘V вставить · Esc закрыть"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.white.opacity(0.4))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 420)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(hex: 0x1A1B1E, opacity: 0.97))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(MeMeetTheme.accentBlue.opacity(0.32), lineWidth: 1)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.55), radius: 20, y: 8)
    }

    @ViewBuilder
    private func toastPillView(_ content: AppState.HUDToastContent) -> some View {
        switch content {
        case .message(let icon, let text):
            let iconColor: Color = icon.contains("exclamationmark")
                ? MeMeetTheme.warningAmber
                : (icon == "sparkles" ? MeMeetTheme.accentBlue : MeMeetTheme.waveformGreen)
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(iconColor)
                Text(text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color(hex: 0x1E1F1E, opacity: 0.96)))
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
            .compositingGroup()
            .shadow(color: .black.opacity(0.45), radius: 12, y: 4)

        case .learned(let pairs, let terms):
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.waveformGreen)

                if !pairs.isEmpty {
                    ForEach(Array(pairs.enumerated()), id: \.element.id) { idx, pair in
                        if idx > 0 {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.3))
                        }
                        HStack(spacing: 5) {
                            Text(pair.wrong)
                                .font(.system(size: 11.5, weight: .regular))
                                .foregroundStyle(Color.white.opacity(0.48))
                                .lineLimit(1)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.36))
                            Text(pair.right)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(MeMeetTheme.waveformGreen)
                                .lineLimit(1)
                        }
                    }
                } else {
                    Text(terms.joined(separator: ", "))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.waveformGreen)
                        .lineLimit(1)
                }

                Button {
                    appState.undoLearnedHUDToast(pairs: pairs, terms: terms)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.6))
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help(appState.tr("Undo and remove learned rule", ru: "Отменить и удалить правило"))
            }
            .padding(.leading, 12)
            .padding(.trailing, 7)
            .padding(.vertical, 5.5)
            .background(Capsule().fill(Color(hex: 0x1E1F1E, opacity: 0.96)))
            .overlay(Capsule().stroke(MeMeetTheme.waveformGreen.opacity(0.28), lineWidth: 1))
            .compositingGroup()
            .shadow(color: .black.opacity(0.5), radius: 14, y: 5)
        }
    }

    private var liveCaptionView: some View {
        HStack(spacing: 0) {
            Group {
                Text(appState.liveCommittedText)
                    .foregroundColor(.white.opacity(0.94))
                + Text(appState.liveCommittedText.isEmpty || appState.livePartialText.isEmpty ? "" : " ")
                + Text(appState.livePartialText)
                    .foregroundColor(.white.opacity(0.54))
            }
            .font(.system(size: 11.5, weight: .regular))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .truncationMode(.head)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .frame(maxWidth: 370)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(hex: 0x1A1B1C, opacity: 0.93)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.38), radius: 10, y: 3)
    }

    private var liveActionPillView: some View {
        let phase = appState.liveActionPhase
        let isBusy: Bool = switch phase {
        case .processing, .acting:
            true
        case .inactive, .listening, .awaitingConfirmation, .holding:
            false
        }
        let isHolding: Bool = {
            if case .holding = phase { return true }
            return false
        }()
        let accentColor: Color = isHolding
            ? MeMeetTheme.warningAmber
            : (isBusy ? MeMeetTheme.accentBlue : MeMeetTheme.recordRed)

        return HStack(spacing: 7) {
            // Pulsing LIVE indicator dot + monospaced LIVE/HOLD badge
            HStack(spacing: 4.5) {
                LivePulseDot(color: accentColor, isPulsing: true)

                Text(isHolding ? "HOLD" : "LIVE")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .tracking(0.5)
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(accentColor.opacity(0.16)))
            }
            .fixedSize()

            // Compact live 120Hz waveform — or crisp mini spinner while Bluetooth mic (AirPods) connects
            if appState.isMicConnecting {
                ProgressView()
                    .controlSize(.mini)
                    .tint(accentColor)
                    .frame(width: 18, height: 16)
                    .fixedSize()
            } else {
                SmoothWaveformCanvas(
                    buffer: appState.waveformBuffer,
                    isFinalizing: isBusy,
                    barColor: accentColor
                )
                .frame(width: 36, height: 16)
                .fixedSize()
            }

            // Concise phase-specific status
            if appState.isMicConnecting {
                Text(appState.tr("Connecting mic…", ru: "Подключаю микрофон…"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.76))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                liveActionStatusView(for: phase)
            }

            // Right-side controls: Release (when holding), Stop current action (when busy) + Exit Live Mode (always)
            HStack(spacing: 5) {
                if isHolding {
                    Button {
                        appState.releaseHeldUIElement()
                    } label: {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.95))
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(MeMeetTheme.warningAmber.opacity(0.32)))
                            .overlay(Circle().stroke(MeMeetTheme.warningAmber.opacity(0.55), lineWidth: 0.75))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(appState.tr("Release held element (Esc or say \"release\")", ru: "Отпустить элемент (Esc или скажите «отпусти»)"))
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                } else if isBusy {
                    Button {
                        appState.cancelCurrentLiveAction()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.92))
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(MeMeetTheme.accentBlue.opacity(0.28)))
                            .overlay(Circle().stroke(MeMeetTheme.accentBlue.opacity(0.45), lineWidth: 0.75))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(appState.tr("Stop current action (Esc)", ru: "Остановить действие (Esc)"))
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }

                Button {
                    appState.stopLiveActionMode(reason: .userButton)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.7))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(appState.tr(
                    "Exit Live Mode (\(appState.liveActionHotkeySummary))",
                    ru: "Выйти из Live-режима (\(appState.liveActionHotkeySummary))"
                ))
            }
            .fixedSize()
        }
        .padding(.leading, 9)
        .padding(.trailing, 7)
        .frame(height: 30)
        .frame(maxWidth: 392)
        .background(Capsule().fill(Color(hex: 0x1A1B1E, opacity: 0.97)))
        .overlay(
            Capsule().stroke(accentColor.opacity(isBusy ? 0.48 : 0.44), lineWidth: 1)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.52), radius: 14, y: 5)
    }

    @ViewBuilder
    private func liveActionStatusView(for phase: LiveActionPhase) -> some View {
        switch phase {
        case .listening:
            if let last = appState.liveActionHistory.last,
               !last.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: last.succeeded ? "checkmark" : "exclamationmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(last.succeeded ? MeMeetTheme.waveformGreen : MeMeetTheme.warningAmber)
                    Text(last.summary)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.82))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            } else {
                Text(appState.tr("Listening for commands…", ru: "Слушаю команды…"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

        case .processing(let cmd):
            let statusText: String = {
                if let custom = appState.voiceCommandStatusText,
                   !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return custom
                }
                let trimmed = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? appState.tr("Thinking…", ru: "Думаю…") : trimmed
            }()
            Text(statusText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)

        case .acting(let summary, let step, let maxSteps):
            let resolvedStep = step ?? appState.activeAgentProgress?.currentStep
            let resolvedMax = maxSteps ?? appState.activeAgentProgress?.maxSteps
            HStack(spacing: 5) {
                if let resolvedStep {
                    let badge = resolvedMax.map { "\(resolvedStep)/\($0)" } ?? "\(resolvedStep)"
                    Text(badge)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(MeMeetTheme.accentBlue.opacity(0.16)))
                        .fixedSize()
                }
                let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedText = trimmedSummary.isEmpty
                    ? (appState.activeAgentProgress?.statusText ?? appState.tr("Running…", ru: "Выполняю…"))
                    : trimmedSummary
                Text(resolvedText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

        case .holding(let label):
            HStack(spacing: 4) {
                Image(systemName: "hand.tap.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.warningAmber)
                Text(appState.tr(
                    "\(label) · say \"release\"",
                    ru: "\(label) · «отпусти»"
                ))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
            }

        case .awaitingConfirmation:
            Text(appState.tr("Say Yes / Cancel", ru: "Скажите «Да» или «Отмена»"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.tail)

        case .inactive:
            EmptyView()
        }
    }

    private var recordingPillView: some View {
        let showControls = appState.activeDictationTrigger == .handsFree
        let commandMode = isVoiceCommand
        let barColor = commandMode ? MeMeetTheme.accentBlue : MeMeetTheme.waveformGreen

        return HStack(spacing: 0) {
            if commandMode {
                HStack(spacing: 3.5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                    if appState.voiceCommandSelectionChars > 0 && appState.dictationPhase == .recording {
                        Text("\(appState.voiceCommandSelectionChars)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MeMeetTheme.accentBlue.opacity(0.95))
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, 5)
            }

            if appState.dictationPhase == .recording && appState.isMicConnecting {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(barColor)
                    Text(appState.tr("Connecting…", ru: "Микрофон…"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.78))
                        .lineLimit(1)
                }
                .padding(.leading, commandMode ? 2 : 10)
                .padding(.trailing, showControls ? 9 : 11)

                if showControls {
                    Button {
                        appState.cancelDictation()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.55))
                            .frame(width: 14, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(appState.tr("Cancel", ru: "Отменить"))
                    .padding(.trailing, 8)
                }
            } else if commandMode && appState.dictationPhase == .finalizing, let status = appState.voiceCommandStatusText {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text(status)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.9))
                        .lineLimit(1)
                }
                .padding(.trailing, 11)
            } else {
                // Native VSync (60/120Hz ProMotion) Canvas waveform with critically damped smoothing
                SmoothWaveformCanvas(
                    buffer: appState.waveformBuffer,
                    isFinalizing: appState.dictationPhase == .finalizing,
                    barColor: barColor
                )
                .frame(width: 42, height: 18)
                .padding(.leading, commandMode ? 2 : 11)
                .padding(.trailing, showControls ? 10 : 11)

                if showControls {
                    // Cancel × icon matching the optical weight of the checkmark
                    Button {
                        appState.cancelDictation()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.55))
                            .frame(width: 14, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(commandMode
                          ? appState.tr("Cancel command", ru: "Отменить команду")
                          : appState.tr("Cancel dictation", ru: "Отменить диктовку"))
                    .padding(.trailing, 7)

                    // Concentric 20×20 circular ✓ commit button inside 28pt capsule (4pt edge margin)
                    Button {
                        appState.finishDictation()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(commandMode ? MeMeetTheme.accentBlue : Color.white.opacity(0.96))
                                .frame(width: 20, height: 20)
                            if appState.dictationPhase == .finalizing {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(commandMode ? .white : .black)
                            } else {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(commandMode ? Color.white : Color(hex: 0x18181A))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.dictationPhase == .finalizing)
                    .help(commandMode
                          ? appState.tr("Run voice command", ru: "Выполнить голосовую команду")
                          : appState.tr("Finish and paste text", ru: "Завершить и вставить текст"))
                    .padding(.trailing, 4)
                }
            }
        }
        .frame(height: 28)
        .background(Capsule().fill(Color(hex: 0x1E1F1E, opacity: 0.96)))
        .overlay(
            Capsule().stroke(
                commandMode ? MeMeetTheme.accentBlue.opacity(0.45) : Color.white.opacity(0.14),
                lineWidth: 1
            )
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.5), radius: 14, y: 5)
    }
}

/// Display-VSync (60/120 Hz ProMotion) GPU Canvas waveform.
/// Runs with dt-normalized asymmetric attack/decay smoothing and zero SwiftUI view-tree diffing.
private struct SmoothWaveformCanvas: View {
    let buffer: WaveformSignalBuffer
    let isFinalizing: Bool
    var barColor: Color = MeMeetTheme.waveformGreen

    private final class SmoothingState {
        var displayed: [Double] = Array(repeating: 0.04, count: 9)
        var lastTimestamp: TimeInterval = 0
    }

    @State private var smoothing = SmoothingState()

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: false)) { timeline in
            Canvas { context, size in
                let now = timeline.date.timeIntervalSinceReferenceDate
                let dt: Double
                if smoothing.lastTimestamp == 0 {
                    dt = 1.0 / 120.0
                } else {
                    dt = min(0.05, max(0.001, now - smoothing.lastTimestamp))
                }
                smoothing.lastTimestamp = now

                let snap = buffer.snapshot()
                let attackAlpha = 1.0 - exp(-dt * 38.0) // crisp, instant rise on voice onset
                let decayAlpha  = 1.0 - exp(-dt * 14.0) // silky, liquid falloff with zero stepping

                let barCount = 9
                let barWidth: CGFloat = 2.0
                let idealSpacing: CGFloat = 3.0
                let maxFittingSpacing = (size.width - CGFloat(barCount) * barWidth) / CGFloat(max(1, barCount - 1))
                let spacing = max(1.0, min(idealSpacing, maxFittingSpacing))
                let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * spacing
                let startX = (size.width - totalWidth) * 0.5
                let midY = size.height * 0.5
                let color = barColor

                for i in 0..<barCount {
                    let target: Double
                    if isFinalizing {
                        let wave = 0.14 + 0.10 * sin(now * 6.5 - Double(i) * 0.55)
                        target = max(0.06, wave)
                    } else if snap.immediate {
                        target = Double(snap.bars[i])
                    } else {
                        let raw = Double(snap.bars[i])
                        // Tiny continuous organic shimmer proportional to live energy so motion feels fluid at 120Hz
                        let shimmer = raw > 0.08 ? sin(now * 9.5 + Double(i) * 0.85) * 0.035 * raw : 0.0
                        target = min(1.0, max(0.0, raw + shimmer))
                    }

                    if snap.immediate && !isFinalizing {
                        smoothing.displayed[i] = target
                    } else {
                        let current = smoothing.displayed[i]
                        let alpha = target > current ? attackAlpha : decayAlpha
                        smoothing.displayed[i] = current + (target - current) * alpha
                    }

                    let level = CGFloat(smoothing.displayed[i])
                    let height = max(2.5, min(size.height, 2.5 + level * (size.height - 2.5)))
                    let x = startX + CGFloat(i) * (barWidth + spacing)
                    let rect = CGRect(x: x, y: midY - height * 0.5, width: barWidth, height: height)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.5)
                    context.fill(path, with: .color(color))
                }
            }
        }
    }
}

/// Smooth, Reduce-Motion-aware pulsing indicator dot for the Live Action Mode HUD pill.
private struct LivePulseDot: View {
    let color: Color
    let isPulsing: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animatePulse = false

    var body: some View {
        ZStack {
            if isPulsing && !reduceMotion {
                Circle()
                    .fill(color.opacity(0.45))
                    .frame(width: 7, height: 7)
                    .scaleEffect(animatePulse ? 2.1 : 1.0)
                    .opacity(animatePulse ? 0.0 : 0.72)
            }
            Circle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
                .shadow(color: color.opacity(0.5), radius: 3)
        }
        .frame(width: 10, height: 10)
        .onAppear {
            restartPulse(active: isPulsing && !reduceMotion)
        }
        .onChange(of: isPulsing) { _, active in
            restartPulse(active: active && !reduceMotion)
        }
        .onChange(of: reduceMotion) { _, reduced in
            restartPulse(active: isPulsing && !reduced)
        }
    }

    private func restartPulse(active: Bool) {
        if active {
            animatePulse = false
            withAnimation(.easeOut(duration: 1.35).repeatForever(autoreverses: false)) {
                animatePulse = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                animatePulse = false
            }
        }
    }
}
