import SwiftUI
import AppKit

/// Manages the sleek bottom-center floating dictation pill HUD (non-activating NSPanel).
@MainActor
final class FloatingHUDController {
    private var panel: NSPanel?
    private weak var appState: AppState?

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
        hosting.frame = NSRect(x: 0, y: 0, width: 460, height: 132)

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
        let width: CGFloat = 460
        let height: CGFloat = 132
        let x = visible.midX - width / 2.0
        let y = visible.minY + 36
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}

struct FloatingHUDView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)

            // Optional toast banner (e.g. "Выучено: Granola")
            if let toast = appState.hudToastMessage, appState.dictationPhase == .idle {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.waveformGreen)
                    Text(toast)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(Color(hex: 0x1D1E1E, opacity: 0.94))
                        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                )
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }

            // Live streaming text preview above the pill when speaking
            if appState.dictationPhase != .idle && appState.showLiveCaptionAboveHUD && !appState.liveDisplayText.isEmpty {
                liveCaptionView
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // Primary floating dark pill with animated green waveform, cancel X, and circular white checkmark
            if appState.dictationPhase != .idle {
                recordingPillView
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .padding(.bottom, 6)
        .frame(width: 460, height: 132, alignment: .bottom)
        .animation(.spring(response: 0.24, dampingFraction: 0.85), value: appState.dictationPhase)
        .animation(.easeOut(duration: 0.16), value: appState.liveDisplayText)
        .animation(.easeOut(duration: 0.18), value: appState.hudToastMessage)
    }

    private var liveCaptionView: some View {
        HStack(spacing: 0) {
            Group {
                Text(appState.liveCommittedText)
                    .foregroundColor(.white.opacity(0.95))
                + Text(appState.liveCommittedText.isEmpty || appState.livePartialText.isEmpty ? "" : " ")
                + Text(appState.livePartialText)
                    .foregroundColor(.white.opacity(0.55))
            }
            .font(.system(size: 12.5, weight: .regular))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .truncationMode(.head)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(maxWidth: 420)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(hex: 0x191A1B, opacity: 0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
    }

    private var recordingPillView: some View {
        HStack(spacing: 12) {
            // 9 green vertical waveform bars (matching Screenshot 1)
            HStack(spacing: 3.5) {
                ForEach(0..<appState.waveformBars.count, id: \.self) { idx in
                    let level = CGFloat(appState.waveformBars[idx])
                    let barHeight: CGFloat = appState.dictationPhase == .finalizing
                        ? 8
                        : max(5, min(22, 4 + level * 18))
                    Capsule()
                        .fill(MeMeetTheme.waveformGreen)
                        .frame(width: 3, height: barHeight)
                        .animation(.interpolatingSpring(stiffness: 320, damping: 24), value: appState.waveformBars[idx])
                }
            }
            .frame(height: 24)
            .padding(.leading, 8)

            // Cancel X button
            Button {
                appState.cancelDictation()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Отменить диктовку")

            // White circular checkmark button (commit & paste)
            Button {
                appState.finishDictation()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: 28, height: 28)
                    if appState.dictationPhase == .finalizing {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.black)
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color(hex: 0x18181A))
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(appState.dictationPhase == .finalizing)
            .help("Завершить и вставить текст")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(Color(hex: 0x202120, opacity: 0.95))
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
    }
}
