import Foundation
import AppKit
import Carbon

/// Registers global shortcuts using Carbon RegisterEventHotKey (works reliably for combo keys
/// even without Accessibility) plus NSEvent global/local monitors for modifier-only shortcuts
/// (Right Option Push-to-Talk & Double-tap Option).
public final class GlobalHotkeyManager: @unchecked Sendable {
    public var preset: HotkeyPreset = .optionSpace {
        didSet { reconfigure() }
    }
    public var mode: HotkeyMode = .toggle {
        didSet { reconfigure() }
    }

    public var onStart: (() -> Void)?
    public var onStop: (() -> Void)?
    public var onToggle: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyUpMonitor: Any?
    private var localKeyUpMonitor: Any?

    private var isComboPressed = false
    private var isRightOptionHeld = false
    private var lastOptionTapTime: TimeInterval = 0
    private var optionDownWithoutOtherKey = false

    private static weak var activeInstance: GlobalHotkeyManager?

    public init() {
        Self.activeInstance = self
    }

    deinit {
        tearDown()
    }

    public func start(preset: HotkeyPreset, mode: HotkeyMode) {
        self.preset = preset
        self.mode = mode
        reconfigure()
    }

    public func tearDown() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyUpMonitor { NSEvent.removeMonitor(m); globalKeyUpMonitor = nil }
        if let m = localKeyUpMonitor { NSEvent.removeMonitor(m); localKeyUpMonitor = nil }
        isComboPressed = false
        isRightOptionHeld = false
    }

    private func reconfigure() {
        tearDown()
        Self.activeInstance = self

        switch preset {
        case .optionSpace:
            registerCarbonHotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
            installComboReleaseMonitors(targetKeyCode: UInt16(kVK_Space))
        case .controlSpace:
            registerCarbonHotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey))
            installComboReleaseMonitors(targetKeyCode: UInt16(kVK_Space))
        case .rightOption:
            installModifierMonitors(doubleTap: false)
        case .fnDoubleTap:
            installModifierMonitors(doubleTap: true)
        }
    }

    private func registerCarbonHotKey(keyCode: UInt32, modifiers: UInt32) {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                guard let mgr = GlobalHotkeyManager.activeInstance, let event else {
                    return noErr
                }
                let kind = GetEventKind(event)
                if kind == UInt32(kEventHotKeyPressed) {
                    mgr.handleComboPressed()
                } else if kind == UInt32(kEventHotKeyReleased) {
                    mgr.handleComboReleased()
                }
                return noErr
            },
            eventTypes.count,
            &eventTypes,
            nil,
            &eventHandlerRef
        )
        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x4D4D4554), id: 1) // 'MMET'
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func installComboReleaseMonitors(targetKeyCode: UInt16) {
        let handler: (NSEvent) -> Void = { [weak self] event in
            guard let self, self.mode == .pushToTalk, self.isComboPressed else { return }
            if event.keyCode == targetKeyCode {
                self.handleComboReleased()
            }
        }
        globalKeyUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyUp, handler: handler)
        localKeyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { event in
            handler(event)
            return event
        }
    }

    private func installModifierMonitors(doubleTap: Bool) {
        let handler: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            if doubleTap {
                self.handleOptionDoubleTap(event)
            } else {
                self.handleRightOption(event)
            }
        }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handler)
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            handler(event)
            return event
        }
    }

    private func handleComboPressed() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.mode == .toggle {
                self.onToggle?()
            } else if !self.isComboPressed {
                self.isComboPressed = true
                self.onStart?()
            }
        }
    }

    private func handleComboReleased() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mode == .pushToTalk, self.isComboPressed else { return }
            self.isComboPressed = false
            self.onStop?()
        }
    }

    private func handleRightOption(_ event: NSEvent) {
        // Right Option keyCode is 61
        guard event.keyCode == UInt16(kVK_RightOption) else { return }
        let optionPressed = event.modifierFlags.contains(.option)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if optionPressed && !self.isRightOptionHeld {
                self.isRightOptionHeld = true
                if self.mode == .toggle {
                    self.onToggle?()
                } else {
                    self.onStart?()
                }
            } else if !optionPressed && self.isRightOptionHeld {
                self.isRightOptionHeld = false
                if self.mode == .pushToTalk {
                    self.onStop?()
                }
            }
        }
    }

    private func handleOptionDoubleTap(_ event: NSEvent) {
        guard event.keyCode == UInt16(kVK_Option) || event.keyCode == UInt16(kVK_RightOption) else { return }
        let optionOnly = event.modifierFlags.intersection([.option, .command, .control, .shift]) == .option
        if optionOnly {
            optionDownWithoutOtherKey = true
        } else if optionDownWithoutOtherKey && !event.modifierFlags.contains(.option) {
            optionDownWithoutOtherKey = false
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastOptionTapTime < 0.35 {
                lastOptionTapTime = 0
                DispatchQueue.main.async { [weak self] in
                    self?.onToggle?()
                }
            } else {
                lastOptionTapTime = now
            }
        }
    }
}
