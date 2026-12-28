import SwiftUI
import AppKit

/// Manages the ultra-compact bottom-center floating dictation pill HUD (non-activating NSPanel).
@MainActor
final class FloatingHUDController {
    private var panel: NSPanel?
    private weak var appState: AppState?

    private static let panelWidth: CGFloat = 380
    private static let panelHeight: CGFloat = 104

    func attach(appState: AppState) {
        self.appState = appState
    }

    func show() {
        ensurePanel()
        reposition()
        panel?.orderFrontRegardless()
    }

    func showToastTemporarily() {
        ensurePanel()
        reposition()
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func ensurePanel() {
        guard panel == nil, let appState else { return }
        let hosting = NSHostingView(rootView: FloatingHUDView(appState: appState))
        hosting.frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)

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
        p.contentView = hosting
        self.panel = p
    }

    private func reposition() {
        guard let panel else { return }
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let x = visible.midX - Self.panelWidth / 2.0
        let y = visible.minY + 14
        panel.setFrame(NSRect(x: x, y: y, width: Self.panelWidth, height: Self.panelHeight), display: true)
    }
}

struct FloatingHUDView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 0)

            // Compact toast pill in the exact same HUD spot:
            // - Learned edit diff: old word (gray) -> new word (green)
            // - Clipboard fallback: Copied to clipboard
            if let toast = appState.hudToast, appState.dictationPhase == .idle {
                toastPillView(toast)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }

            // Compact live streaming caption above the pill when speaking
            if appState.dictationPhase != .idle && appState.showLiveCaptionAboveHUD && !appState.liveDisplayText.isEmpty {
                liveCaptionView
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // Ultra-compact floating dark pill (~116×30 pt) with 9 thin green waveform bars, × and ✓
            if appState.dictationPhase != .idle {
                recordingPillView
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .padding(.bottom, 4)
        .frame(width: 380, height: 104, alignment: .bottom)
        .animation(.spring(response: 0.22, dampingFraction: 0.86), value: appState.dictationPhase)
        .animation(.easeOut(duration: 0.14), value: appState.liveDisplayText)
        .animation(.easeOut(duration: 0.16), value: appState.hudToast)
    }

    @ViewBuilder
    private func toastPillView(_ content: AppState.HUDToastContent) -> some View {
        switch content {
        case .message(let icon, let text):
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.waveformGreen)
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
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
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
        .frame(maxWidth: 350)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(hex: 0x1A1B1C, opacity: 0.93)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.38), radius: 10, y: 3)
    }

    private var recordingPillView: some View {
        let showControls = appState.activeDictationTrigger == .handsFree

        return HStack(spacing: 0) {
            // 9 dynamic FFT-driven lime-green vertical waveform bars (~47 FPS + spectral flux)
            HStack(spacing: 3) {
                ForEach(0..<appState.waveformBars.count, id: \.self) { idx in
                    let level = CGFloat(appState.waveformBars[idx])
                    let barHeight: CGFloat = appState.dictationPhase == .finalizing
                        ? 4
                        : max(2.5, min(18, 2.5 + level * 15.5))
                    Capsule()
                        .fill(MeMeetTheme.waveformGreen)
                        .frame(width: 2, height: barHeight)
                        .animation(.easeOut(duration: 0.045), value: appState.waveformBars[idx])
                }
            }
            .frame(height: 18)
            .padding(.leading, 11)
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
                .help(appState.tr("Cancel dictation", ru: "Отменить диктовку"))
                .padding(.trailing, 7)

                // Concentric 20×20 white circular ✓ commit button inside 28pt capsule (4pt edge margin)
                Button {
                    appState.finishDictation()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.96))
                            .frame(width: 20, height: 20)
                        if appState.dictationPhase == .finalizing {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.black)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color(hex: 0x18181A))
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(appState.dictationPhase == .finalizing)
                .help(appState.tr("Finish and paste text", ru: "Завершить и вставить текст"))
                .padding(.trailing, 4)
            }
        }
        .frame(height: 28)
        .background(Capsule().fill(Color(hex: 0x1E1F1E, opacity: 0.96)))
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
        .compositingGroup()
        .shadow(color: .black.opacity(0.5), radius: 14, y: 5)
    }
}
