import Foundation
import AppKit
import Carbon

/// Supports TWO simultaneous customizable global shortcuts + Granola-style ergonomics:
/// 1. `pushToTalkBinding`: Hold to dictate, release to finish & paste.
/// 2. `toggleBinding`: Press once to start hands-free dictation; press again OR tap the shortcut's
///    modifier key / Push-to-Talk key cleanly once to finish & paste!
/// 3. Dynamic `Esc` cancel hotkey registered ONLY while dictation is active (so Escape is cleanly
///    swallowed during dictation without closing dialogs in other apps, and untouched when idle).
public final class GlobalHotkeyManager: @unchecked Sendable {
    public var pushToTalkBinding: HotkeyBinding? {
        didSet { reconfigure() }
    }
    public var toggleBinding: HotkeyBinding? {
        didSet { reconfigure() }
    }
    public var cancelBinding: HotkeyBinding? {
        didSet { updateCancelHotKey() }
    }
    /// Set true while the user is recording a new shortcut in Settings so hotkeys don't trigger mid-bind.
    public var isSuspended: Bool = false {
        didSet { updateCancelHotKey() }
    }

    /// Updated by AppState as dictation enters/leaves active states.
    public var isDictationActive: Bool = false {
        didSet {
            if isDictationActive != oldValue {
                updateCancelHotKey()
            }
        }
    }
    public var isHandsFreeActive: Bool = false {
        didSet {
            if isHandsFreeActive && !oldValue {
                handsFreeStartedUptime = ProcessInfo.processInfo.systemUptime
                pendingHandsFreeQuickStopKeyCode = nil
                modifierInterruptedByOtherKey = false
            } else if !isHandsFreeActive {
                pendingHandsFreeQuickStopKeyCode = nil
            }
        }
    }

    public var onPushToTalkStart: (() -> Void)?
    public var onPushToTalkStop: (() -> Void)?
    public var onToggle: (() -> Void)?
    public var onHandsFreeQuickFinish: (() -> Void)?
    public var onCancel: (() -> Void)?

    private var pttHotKeyRef: EventHotKeyRef?
    private var toggleHotKeyRef: EventHotKeyRef?
    private var cancelHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var localKeyDownMonitor: Any?

    private var isPTTComboHeld = false
    private var isPTTModifierHeld = false
    private var isToggleModifierHeld = false
    private var modifierInterruptedByOtherKey = false
    private var handsFreeStartedUptime: TimeInterval = 0
    private var pendingHandsFreeQuickStopKeyCode: UInt16?

    private static weak var activeInstance: GlobalHotkeyManager?
    private static let signature: OSType = 0x4D4D4554 // 'MMET'
    private static let pttHotKeyID: UInt32 = 1
    private static let toggleHotKeyID: UInt32 = 2
    private static let escHotKeyID: UInt32 = 3

    public init() {
        Self.activeInstance = self
    }

    deinit {
        tearDown()
    }

    public func configure(pushToTalk: HotkeyBinding?, toggle: HotkeyBinding?, cancel: HotkeyBinding?) {
        self.pushToTalkBinding = pushToTalk
        self.toggleBinding = toggle
        self.cancelBinding = cancel
        reconfigure()
    }

    public func tearDown() {
        if let ref = pttHotKeyRef { UnregisterEventHotKey(ref); pttHotKeyRef = nil }
        if let ref = toggleHotKeyRef { UnregisterEventHotKey(ref); toggleHotKeyRef = nil }
        if let ref = cancelHotKeyRef { UnregisterEventHotKey(ref); cancelHotKeyRef = nil }
        if let handler = eventHandlerRef { RemoveEventHandler(handler); eventHandlerRef = nil }
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyDownMonitor { NSEvent.removeMonitor(m); globalKeyDownMonitor = nil }
        if let m = localKeyDownMonitor { NSEvent.removeMonitor(m); localKeyDownMonitor = nil }
        isPTTComboHeld = false
        isPTTModifierHeld = false
        isToggleModifierHeld = false
        modifierInterruptedByOtherKey = false
        pendingHandsFreeQuickStopKeyCode = nil
    }

    private func reconfigure() {
        tearDown()
        Self.activeInstance = self

        installCarbonHandler()
        if let ptt = pushToTalkBinding, !ptt.isModifierOnly {
            let id = EventHotKeyID(signature: Self.signature, id: Self.pttHotKeyID)
            RegisterEventHotKey(UInt32(ptt.keyCode), ptt.carbonModifiers, id, GetApplicationEventTarget(), 0, &pttHotKeyRef)
        }
        if let tog = toggleBinding, !tog.isModifierOnly, tog != pushToTalkBinding {
            let id = EventHotKeyID(signature: Self.signature, id: Self.toggleHotKeyID)
            RegisterEventHotKey(UInt32(tog.keyCode), tog.carbonModifiers, id, GetApplicationEventTarget(), 0, &toggleHotKeyRef)
        }
        updateCancelHotKey()

        // Always install modifier monitors so both modifier-only shortcuts AND Granola-style single-modifier
        // finish in Hands-Free mode work seamlessly.
        installModifierMonitors()
    }

    private func updateCancelHotKey() {
        if let ref = cancelHotKeyRef {
            UnregisterEventHotKey(ref)
            cancelHotKeyRef = nil
        }
        if isDictationActive, !isSuspended, let cancel = cancelBinding, !cancel.isModifierOnly {
            let id = EventHotKeyID(signature: Self.signature, id: Self.escHotKeyID)
            RegisterEventHotKey(UInt32(cancel.keyCode), cancel.carbonModifiers, id, GetApplicationEventTarget(), 0, &cancelHotKeyRef)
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
                } else if hkID.id == GlobalHotkeyManager.escHotKeyID {
                    if kind == UInt32(kEventHotKeyPressed) {
                        DispatchQueue.main.async { mgr.onCancel?() }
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

        // Track if another regular key was pressed while holding a modifier (so ⌘+C / ⌥+A never falsely triggers stop)
        let keyDownHandler: (NSEvent) -> Void = { [weak self] _ in
            guard let self else { return }
            if self.isToggleModifierHeld || self.pendingHandsFreeQuickStopKeyCode != nil {
                self.modifierInterruptedByOtherKey = true
                self.pendingHandsFreeQuickStopKeyCode = nil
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

        // Optional modifier-only cancel shortcut while dictating
        if isDictationActive, let cancel = cancelBinding, cancel.isModifierOnly, cancel.keyCode == code, isPressed {
            DispatchQueue.main.async { [weak self] in
                self?.onCancel?()
            }
            return
        }

        // 0. Granola-style quick single-modifier tap to finish Hands-Free dictation!
        //    e.g., started Hands-Free with ⌘+Space or ⌥+Space -> later tap ⌘ or ⌥ (or PTT modifier) once to finish.
        if isHandsFreeActive && isHandsFreeQuickStopModifier(keyCode: code) {
            let now = ProcessInfo.processInfo.systemUptime
            if isPressed {
                // Only arm on a fresh press at least 0.35s after Hands-Free began (ignoring release of start chord)
                if now - handsFreeStartedUptime >= 0.35 {
                    pendingHandsFreeQuickStopKeyCode = code
                    modifierInterruptedByOtherKey = false
                }
            } else if pendingHandsFreeQuickStopKeyCode == code {
                pendingHandsFreeQuickStopKeyCode = nil
                if !modifierInterruptedByOtherKey {
                    DispatchQueue.main.async { [weak self] in
                        self?.onHandsFreeQuickFinish?()
                    }
                }
                modifierInterruptedByOtherKey = false
            }
            return
        }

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

    /// Returns true if `keyCode` is either the Push-to-Talk modifier OR a modifier used in `toggleBinding`
    /// (for example, tapping `⌘` finishes a `⌘ Space` hands-free session, tapping `⌥` finishes `⌥ Space`).
    private func isHandsFreeQuickStopModifier(keyCode: UInt16) -> Bool {
        if let ptt = pushToTalkBinding, ptt.isModifierOnly, ptt.keyCode == keyCode {
            return true
        }
        guard let tog = toggleBinding else { return false }
        if tog.isModifierOnly && tog.keyCode == keyCode {
            return true
        }
        let mods = tog.modifierFlagsRaw
        switch keyCode {
        case 54, 55: return (mods & (1 << 20)) != 0 // Command
        case 58, 61: return (mods & (1 << 19)) != 0 // Option
        case 59, 62: return (mods & (1 << 18)) != 0 // Control
        case 56, 60: return (mods & (1 << 17)) != 0 // Shift
        default: return false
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
