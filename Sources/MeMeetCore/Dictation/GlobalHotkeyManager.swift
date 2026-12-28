import Foundation
import AppKit
import Carbon

/// Supports TWO simultaneous customizable global shortcuts:
/// 1. `pushToTalkBinding`: Hold to dictate, release to finish & paste.
/// 2. `toggleBinding`: Press once to start hands-free dictation, press again (or click ✓) to finish & paste.
///
/// Works for both key combinations (via Carbon RegisterEventHotKey so keystrokes don't leak into active apps)
/// and standalone modifier keys like Right Option / Right Command (via NSEvent flagsChanged monitors).
public final class GlobalHotkeyManager: @unchecked Sendable {
    public var pushToTalkBinding: HotkeyBinding? {
        didSet { reconfigure() }
    }
    public var toggleBinding: HotkeyBinding? {
        didSet { reconfigure() }
    }
    /// Set true while the user is recording a new shortcut in Settings so hotkeys don't trigger mid-bind.
    public var isSuspended: Bool = false

    public var onPushToTalkStart: (() -> Void)?
    public var onPushToTalkStop: (() -> Void)?
    public var onToggle: (() -> Void)?

    private var pttHotKeyRef: EventHotKeyRef?
    private var toggleHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var localKeyDownMonitor: Any?

    private var isPTTComboHeld = false
    private var isPTTModifierHeld = false
    private var isToggleModifierHeld = false
    private var modifierInterruptedByOtherKey = false

    private static weak var activeInstance: GlobalHotkeyManager?
    private static let signature: OSType = 0x4D4D4554 // 'MMET'
    private static let pttHotKeyID: UInt32 = 1
    private static let toggleHotKeyID: UInt32 = 2

    public init() {
        Self.activeInstance = self
    }

    deinit {
        tearDown()
    }

    public func configure(pushToTalk: HotkeyBinding?, toggle: HotkeyBinding?) {
        self.pushToTalkBinding = pushToTalk
        self.toggleBinding = toggle
        reconfigure()
    }

    public func tearDown() {
        if let ref = pttHotKeyRef { UnregisterEventHotKey(ref); pttHotKeyRef = nil }
        if let ref = toggleHotKeyRef { UnregisterEventHotKey(ref); toggleHotKeyRef = nil }
        if let handler = eventHandlerRef { RemoveEventHandler(handler); eventHandlerRef = nil }
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyDownMonitor { NSEvent.removeMonitor(m); globalKeyDownMonitor = nil }
        if let m = localKeyDownMonitor { NSEvent.removeMonitor(m); localKeyDownMonitor = nil }
        isPTTComboHeld = false
        isPTTModifierHeld = false
        isToggleModifierHeld = false
        modifierInterruptedByOtherKey = false
    }

    private func reconfigure() {
        tearDown()
        Self.activeInstance = self

        let needsCarbon = (pushToTalkBinding?.isModifierOnly == false) || (toggleBinding?.isModifierOnly == false)
        if needsCarbon {
            installCarbonHandler()
            if let ptt = pushToTalkBinding, !ptt.isModifierOnly {
                let id = EventHotKeyID(signature: Self.signature, id: Self.pttHotKeyID)
                RegisterEventHotKey(UInt32(ptt.keyCode), ptt.carbonModifiers, id, GetApplicationEventTarget(), 0, &pttHotKeyRef)
            }
            if let tog = toggleBinding, !tog.isModifierOnly, tog != pushToTalkBinding {
                let id = EventHotKeyID(signature: Self.signature, id: Self.toggleHotKeyID)
                RegisterEventHotKey(UInt32(tog.keyCode), tog.carbonModifiers, id, GetApplicationEventTarget(), 0, &toggleHotKeyRef)
            }
        }

        let needsModifierMonitor = (pushToTalkBinding?.isModifierOnly == true) || (toggleBinding?.isModifierOnly == true)
        if needsModifierMonitor {
            installModifierMonitors()
        }
    }

    private func installCarbonHandler() {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        _ = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                guard let mgr = GlobalHotkeyManager.activeInstance, let event, !mgr.isSuspended else {
                    return noErr
                }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard err == noErr else { return noErr }
                let kind = GetEventKind(event)

                if hkID.id == GlobalHotkeyManager.pttHotKeyID {
                    if kind == UInt32(kEventHotKeyPressed) {
                        mgr.handlePTTComboDown()
                    } else if kind == UInt32(kEventHotKeyReleased) {
                        mgr.handlePTTComboUp()
                    }
                } else if hkID.id == GlobalHotkeyManager.toggleHotKeyID {
                    if kind == UInt32(kEventHotKeyPressed) {
                        DispatchQueue.main.async { mgr.onToggle?() }
                    }
                }
                return noErr
            },
            eventTypes.count,
            &eventTypes,
            nil,
            &eventHandlerRef
        )
    }

    private func installModifierMonitors() {
        let flagsHandler: (NSEvent) -> Void = { [weak self] event in
            guard let self, !self.isSuspended else { return }
            self.handleFlagsChanged(event)
        }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flagsHandler)
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            flagsHandler(event)
            return event
        }

        // Track if another regular key was pressed while holding a modifier (so Right ⌥ + A doesn't fire toggle)
        let keyDownHandler: (NSEvent) -> Void = { [weak self] _ in
            guard let self else { return }
            if self.isToggleModifierHeld {
                self.modifierInterruptedByOtherKey = true
            }
        }
        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keyDownHandler)
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            keyDownHandler(event)
            return event
        }
    }

    private func handlePTTComboDown() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isPTTComboHeld else { return }
            self.isPTTComboHeld = true
            self.onPushToTalkStart?()
        }
    }

    private func handlePTTComboUp() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPTTComboHeld else { return }
            self.isPTTComboHeld = false
            self.onPushToTalkStop?()
        }
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        let code = event.keyCode
        let isPressed = Self.isModifierKeyPressed(keyCode: code, flags: event.modifierFlags)

        // 1. Push-to-Talk standalone modifier
        if let ptt = pushToTalkBinding, ptt.isModifierOnly, ptt.keyCode == code {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if isPressed && !self.isPTTModifierHeld {
                    self.isPTTModifierHeld = true
                    self.onPushToTalkStart?()
                } else if !isPressed && self.isPTTModifierHeld {
                    self.isPTTModifierHeld = false
                    self.onPushToTalkStop?()
                }
            }
            return
        }

        // 2. Toggle standalone modifier (triggers on clean release with no other key pressed)
        if let tog = toggleBinding, tog.isModifierOnly, tog.keyCode == code {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if isPressed && !self.isToggleModifierHeld {
                    self.isToggleModifierHeld = true
                    self.modifierInterruptedByOtherKey = false
                } else if !isPressed && self.isToggleModifierHeld {
                    self.isToggleModifierHeld = false
                    if !self.modifierInterruptedByOtherKey {
                        self.onToggle?()
                    }
                    self.modifierInterruptedByOtherKey = false
                }
            }
        }
    }

    public static func isModifierKeyPressed(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        switch keyCode {
        case 58, 61: return flags.contains(.option)
        case 55, 54: return flags.contains(.command)
        case 59, 62: return flags.contains(.control)
        case 56, 60: return flags.contains(.shift)
        case 63: return flags.contains(.function)
        default: return false
        }
    }

    public static func relevantModifierMask(from flags: NSEvent.ModifierFlags) -> UInt {
        flags.intersection([.command, .option, .control, .shift]).rawValue
    }
}
