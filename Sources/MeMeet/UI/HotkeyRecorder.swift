import SwiftUI
import AppKit
import MeMeetCore

/// Configures the macOS window so content extends cleanly into the titlebar area
/// for a single-row slim header aligned vertically with the traffic lights.
struct WindowTitlebarConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                configure(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            configure(window)
        }
    }

    private func configure(_ window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.toolbarStyle = .unifiedCompact
        window.isMovableByWindowBackground = false
        window.backgroundColor = NSColor(red: 0.082, green: 0.082, blue: 0.09, alpha: 1.0)
    }
}

/// Allows dragging the window from empty areas of the custom slim header bar.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Interactive shortcut recorder: click to bind any key combination (e.g. ⌥ Space, ⌘ ⇧ D)
/// OR any standalone modifier key (e.g. Right ⌥, Right ⌘, Fn). Press Esc to cancel.
struct HotkeyRecorderButton: View {
    @Binding var binding: HotkeyBinding?
    var placeholder: String = "Назначить…"
    var onRecordingStateChange: ((Bool) -> Void)?

    @State private var isRecording = false
    @State private var keyDownMonitor: Any?
    @State private var flagsMonitor: Any?
    @State private var pendingModifierCode: UInt16?
    @State private var modifierSawOtherKey = false

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                HStack(spacing: 6) {
                    if isRecording {
                        Circle()
                            .fill(MeMeetTheme.accentBlue)
                            .frame(width: 6, height: 6)
                        Text("Нажмите клавиши…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                    } else if let binding {
                        Text(binding.displayString)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(MeMeetTheme.textPrimary)
                    } else {
                        Text(placeholder)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(MeMeetTheme.textMuted)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isRecording ? MeMeetTheme.accentBlue.opacity(0.22) : Color.white.opacity(0.07))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(isRecording ? MeMeetTheme.accentBlue : MeMeetTheme.strongBorder, lineWidth: 1)
                        )
                )
            }
            .buttonStyle(.plain)

            if binding != nil && !isRecording {
                Button {
                    binding = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(MeMeetTheme.textMuted)
                }
                .buttonStyle(.plain)
                .help("Очистить хоткей")
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        stopRecording()
        isRecording = true
        pendingModifierCode = nil
        modifierSawOtherKey = false
        onRecordingStateChange?(true)

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            let mods = GlobalHotkeyManager.relevantModifierMask(from: event.modifierFlags)

            // Plain Escape cancels recording
            if code == 53 && mods == 0 {
                stopRecording()
                return nil
            }

            // Require at least one modifier or a function key (F1..F12) for non-modifier shortcuts
            let isFunctionKey = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].contains(Int(code))
            if mods != 0 || isFunctionKey {
                modifierSawOtherKey = true
                binding = HotkeyBinding(keyCode: code, modifierFlagsRaw: mods, isModifierOnly: false)
                stopRecording()
                return nil
            }
            return nil
        }

        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let code = event.keyCode
            let isPressed = GlobalHotkeyManager.isModifierKeyPressed(keyCode: code, flags: event.modifierFlags)
            let isKnownModifier = [54, 55, 56, 58, 59, 60, 61, 62, 63].contains(Int(code))
            guard isKnownModifier else { return event }

            if isPressed {
                pendingModifierCode = code
                modifierSawOtherKey = false
            } else if pendingModifierCode == code {
                if !modifierSawOtherKey {
                    binding = HotkeyBinding(keyCode: code, modifierFlagsRaw: 0, isModifierOnly: true)
                    stopRecording()
                }
                pendingModifierCode = nil
            }
            return event
        }
    }

    private func stopRecording() {
        if let m = keyDownMonitor { NSEvent.removeMonitor(m); keyDownMonitor = nil }
        if let m = flagsMonitor { NSEvent.removeMonitor(m); flagsMonitor = nil }
        if isRecording {
            isRecording = false
            onRecordingStateChange?(false)
        }
        pendingModifierCode = nil
        modifierSawOtherKey = false
    }
}
