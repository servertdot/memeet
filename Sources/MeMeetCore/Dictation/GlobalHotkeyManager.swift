import Foundation
import AppKit
import Carbon

/// Temporary head-of-stream `CGEventTap` used while recording a new shortcut in Settings.
/// Runs BEFORE Raycast, Spotlight, and Carbon HotKeys so combinations like `Right ⌘ + Space`
/// can be captured cleanly without triggering Raycast/Spotlight.
public final class HotkeyCaptureTap: @unchecked Sendable {
    public var onCaptured: ((HotkeyBinding) -> Void)?
    public var onCancelled: (() -> Void)?

    private let allowEscapeAsBinding: Bool
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var pendingModifierCode: UInt16?
    private var modifierSawOtherKey = false

    public init(allowEscapeAsBinding: Bool) {
        self.allowEscapeAsBinding = allowEscapeAsBinding
    }

    deinit {
        stop()
    }

    /// Starts the head-insert event tap. Returns `false` if Accessibility permission is not yet granted.
    @discardableResult
    public func start() -> Bool {
        stop()
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let capture = Unmanaged<HotkeyCaptureTap>.fromOpaque(userInfo).takeUnretainedValue()
            return capture.handle(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        pendingModifierCode = nil
        modifierSawOtherKey = false
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let cgFlags = event.flags
        let mods = GlobalHotkeyManager.relevantModifierMask(from: cgFlags)
        let devBits = cgFlags.rawValue & HotkeyBinding.allDeviceModifierMask

        if type == .keyDown {
            // Plain Esc either binds Esc (for cancel shortcut) or cancels recording
            if code == 53 && mods == 0 {
                modifierSawOtherKey = true
                if allowEscapeAsBinding {
                    let binding = HotkeyBinding(keyCode: 53, modifierFlagsRaw: 0, isModifierOnly: false)
                    DispatchQueue.main.async { [weak self] in
                        self?.onCaptured?(binding)
                    }
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.onCancelled?()
                    }
                }
                return nil
            }

            let isFunctionKey = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].contains(Int(code))
            if mods != 0 || isFunctionKey {
                modifierSawOtherKey = true
                // Preserve exact left/right modifier specificity when any right-side modifier is used
                // (e.g. Right ⌘ + Space stays completely separate from Raycast's Left ⌘ + Space).
                let requiredDevice: UInt64? = (devBits & HotkeyBinding.rightSideModifierMask) != 0 ? devBits : nil
                let binding = HotkeyBinding(
                    keyCode: code,
                    modifierFlagsRaw: mods,
                    isModifierOnly: false,
                    requiredDeviceModifierMask: requiredDevice
                )
                DispatchQueue.main.async { [weak self] in
                    self?.onCaptured?(binding)
                }
                return nil // Swallow so Raycast / Spotlight never open!
            }
            return nil
        }

        if type == .flagsChanged {
            let isKnownModifier = [54, 55, 56, 58, 59, 60, 61, 62, 63].contains(Int(code))
            guard isKnownModifier else { return Unmanaged.passUnretained(event) }

            let isPressed = GlobalHotkeyManager.isModifierKeyPressed(keyCode: code, cgFlags: cgFlags)
            if isPressed {
                pendingModifierCode = code
                modifierSawOtherKey = false
            } else if pendingModifierCode == code {
                if !modifierSawOtherKey {
                    let binding = HotkeyBinding(keyCode: code, modifierFlagsRaw: 0, isModifierOnly: true)
                    DispatchQueue.main.async { [weak self] in
                        self?.onCaptured?(binding)
                    }
                }
                pendingModifierCode = nil
            }
            return Unmanaged.passUnretained(event)
        }

        return Unmanaged.passUnretained(event)
    }
}

/// Supports TWO simultaneous customizable global shortcuts + Granola-style ergonomics:
/// 1. `pushToTalkBinding`: Hold to dictate, release to finish & paste.
/// 2. `toggleBinding`: Press once to start hands-free dictation; press again OR tap the shortcut's
///    modifier key / Push-to-Talk key cleanly once to finish & paste!
/// 3. Optional dynamic cancel hotkey (e.g. `Esc`) active ONLY while dictating.
///
/// Primary path uses a head-of-stream `CGEventTap` (`.cgSessionEventTap` + `.headInsertEventTap`),
/// which distinguishes Left vs Right modifiers (`Right ⌘ + Space` vs Raycast's `Left ⌘ + Space`)
/// and intercepts before Raycast/Spotlight. Falls back to Carbon `RegisterEventHotKey` + `NSEvent`
/// monitors automatically if Accessibility permission has not been granted yet.
public final class GlobalHotkeyManager: @unchecked Sendable {
    public var pushToTalkBinding: HotkeyBinding? {
        didSet { reconfigure() }
    }
    public var toggleBinding: HotkeyBinding? {
        didSet { reconfigure() }
    }
    public var voiceCommandBinding: HotkeyBinding? {
        didSet { reconfigure() }
    }
    public var liveActionBinding: HotkeyBinding? {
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
    /// Updated by AppState as Live Action Mode enters/leaves active states.
    public var isLiveActionActive: Bool = false {
        didSet {
            if isLiveActionActive {
                pendingHandsFreeQuickStopKeyCode = nil
            }
            updateCancelHotKey()
        }
    }
    public var isHandsFreeActive: Bool = false {
        didSet {
            if isHandsFreeActive && !oldValue {
                handsFreeStartedUptime = ProcessInfo.processInfo.systemUptime
                pendingHandsFreeQuickStopKeyCode = nil
                modifierInterruptedByOtherKey = false
                isPTTModifierHeld = false
                isPTTComboHeld = false
                isVoiceCommandModifierHeld = false
                isLiveActionModifierHeld = false
            } else if !isHandsFreeActive {
                pendingHandsFreeQuickStopKeyCode = nil
            }
        }
    }

    public var onPushToTalkStart: (() -> Void)?
    public var onPushToTalkStop: (() -> Void)?
    public var onToggle: (() -> Void)?
    public var onVoiceCommandStart: (() -> Void)?
    public var onVoiceCommandStop: (() -> Void)?
    public var onVoiceCommandToggle: (() -> Void)?
    public var onLiveActionToggle: (() -> Void)?
    public var onHandsFreeQuickFinish: (() -> Void)?
    public var onCancel: (() -> Void)?

    // Head-of-stream CGEventTap (active when Accessibility is granted)
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var swallowedKeyUpCodes: Set<UInt16> = []

    // Carbon fallback (used only when CGEventTap cannot be created due to missing Accessibility)
    private var pttHotKeyRef: EventHotKeyRef?
    private var toggleHotKeyRef: EventHotKeyRef?
    private var voiceCommandHotKeyRef: EventHotKeyRef?
    private var liveActionHotKeyRef: EventHotKeyRef?
    private var cancelHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var localKeyDownMonitor: Any?

    private var isPTTComboHeld = false
    private var isPTTModifierHeld = false
    private var isVoiceCommandModifierHeld = false
    private var isToggleModifierHeld = false
    private var isLiveActionModifierHeld = false
    private var modifierInterruptedByOtherKey = false
    private var handsFreeStartedUptime: TimeInterval = 0
    private var pendingHandsFreeQuickStopKeyCode: UInt16?

    private static weak var activeInstance: GlobalHotkeyManager?
    private static let signature: OSType = 0x4D4D4554 // 'MMET'
    private static let pttHotKeyID: UInt32 = 1
    private static let toggleHotKeyID: UInt32 = 2
    private static let escHotKeyID: UInt32 = 3
    private static let voiceCommandHotKeyID: UInt32 = 4
    private static let liveActionHotKeyID: UInt32 = 5

    public var isUsingEventTap: Bool { eventTap != nil }

    public init() {
        Self.activeInstance = self
    }

    deinit {
        tearDown()
    }

    public func configure(
        pushToTalk: HotkeyBinding?,
        toggle: HotkeyBinding?,
        voiceCommand: HotkeyBinding? = nil,
        liveAction: HotkeyBinding? = nil,
        cancel: HotkeyBinding?
    ) {
        self.pushToTalkBinding = pushToTalk
        self.toggleBinding = toggle
        self.voiceCommandBinding = voiceCommand
        self.liveActionBinding = liveAction
        self.cancelBinding = cancel
        reconfigure()
    }

    /// Call when Accessibility permission becomes granted to upgrade from Carbon fallback to CGEventTap.
    public func refreshTapIfNeeded() {
        if eventTap == nil {
            reconfigure()
        }
    }

    public func tearDown() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        swallowedKeyUpCodes.removeAll()

        if let ref = pttHotKeyRef { UnregisterEventHotKey(ref); pttHotKeyRef = nil }
        if let ref = toggleHotKeyRef { UnregisterEventHotKey(ref); toggleHotKeyRef = nil }
        if let ref = voiceCommandHotKeyRef { UnregisterEventHotKey(ref); voiceCommandHotKeyRef = nil }
        if let ref = liveActionHotKeyRef { UnregisterEventHotKey(ref); liveActionHotKeyRef = nil }
        if let ref = cancelHotKeyRef { UnregisterEventHotKey(ref); cancelHotKeyRef = nil }
        if let handler = eventHandlerRef { RemoveEventHandler(handler); eventHandlerRef = nil }
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyDownMonitor { NSEvent.removeMonitor(m); globalKeyDownMonitor = nil }
        if let m = localKeyDownMonitor { NSEvent.removeMonitor(m); localKeyDownMonitor = nil }

        isPTTComboHeld = false
        isPTTModifierHeld = false
        isVoiceCommandModifierHeld = false
        isToggleModifierHeld = false
        isLiveActionModifierHeld = false
        modifierInterruptedByOtherKey = false
        pendingHandsFreeQuickStopKeyCode = nil
    }

    private func reconfigure() {
        tearDown()
        Self.activeInstance = self

        if installEventTap() {
            return
        }

        // Fallback when Accessibility permission is not yet granted
        installCarbonHandler()
        if let ptt = pushToTalkBinding, !ptt.isModifierOnly, ptt.requiredDeviceModifierMask == nil {
            let id = EventHotKeyID(signature: Self.signature, id: Self.pttHotKeyID)
            RegisterEventHotKey(UInt32(ptt.keyCode), ptt.carbonModifiers, id, GetApplicationEventTarget(), 0, &pttHotKeyRef)
        }
        if let tog = toggleBinding, !tog.isModifierOnly, tog != pushToTalkBinding, tog.requiredDeviceModifierMask == nil {
            let id = EventHotKeyID(signature: Self.signature, id: Self.toggleHotKeyID)
            RegisterEventHotKey(UInt32(tog.keyCode), tog.carbonModifiers, id, GetApplicationEventTarget(), 0, &toggleHotKeyRef)
        }
        if let cmd = voiceCommandBinding, !cmd.isModifierOnly, cmd != pushToTalkBinding, cmd != toggleBinding, cmd.requiredDeviceModifierMask == nil {
            let id = EventHotKeyID(signature: Self.signature, id: Self.voiceCommandHotKeyID)
            RegisterEventHotKey(UInt32(cmd.keyCode), cmd.carbonModifiers, id, GetApplicationEventTarget(), 0, &voiceCommandHotKeyRef)
        }
        if let live = liveActionBinding,
           !live.isModifierOnly,
           live != pushToTalkBinding,
           live != toggleBinding,
           live != voiceCommandBinding,
           live.requiredDeviceModifierMask == nil {
            let id = EventHotKeyID(signature: Self.signature, id: Self.liveActionHotKeyID)
            RegisterEventHotKey(UInt32(live.keyCode), live.carbonModifiers, id, GetApplicationEventTarget(), 0, &liveActionHotKeyRef)
        }
        updateCancelHotKey()
        installModifierMonitors()
    }

    // MARK: - Head-of-Stream CGEventTap

    private func installEventTap() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let mgr = Unmanaged<GlobalHotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()
            return mgr.handleTapEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard !isSuspended else {
            return Unmanaged.passUnretained(event)
        }

        // Never intercept synthetic keystrokes generated by MeMeet itself (e.g. `press_hotkey("escape")` in Live Mode).
        if event.getIntegerValueField(.eventSourceUserData) == InputPrimitivesEngine.syntheticEventUserDataMarker {
            return Unmanaged.passUnretained(event)
        }

        let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let cgFlags = event.flags
        let mods = Self.relevantModifierMask(from: cgFlags)
        let devBits = cgFlags.rawValue & HotkeyBinding.allDeviceModifierMask

        switch type {
        case .keyDown:
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

            // 1. Active cancel hotkey (e.g. Esc) — only while dictating or Live Action Mode is active
            if (isDictationActive || isLiveActionActive), let cancel = cancelBinding,
               cancel.matchesCombo(keyCode: code, modifierFlagsRaw: mods, deviceFlagsRaw: devBits) {
                swallowedKeyUpCodes.insert(code)
                if !isRepeat {
                    DispatchQueue.main.async { [weak self] in self?.onCancel?() }
                }
                return nil
            }

            // 2. Voice Command combo shortcut (e.g. ⌥ ⇧ Space)
            if let cmd = voiceCommandBinding,
               cmd.matchesCombo(keyCode: code, modifierFlagsRaw: mods, deviceFlagsRaw: devBits) {
                swallowedKeyUpCodes.insert(code)
                modifierInterruptedByOtherKey = true
                pendingHandsFreeQuickStopKeyCode = nil
                if !isRepeat {
                    DispatchQueue.main.async { [weak self] in self?.onVoiceCommandToggle?() }
                }
                return nil
            }

            // 2b. Live Action Mode combo shortcut (e.g. ⌃ ⌥ Space)
            if let live = liveActionBinding,
               live.matchesCombo(keyCode: code, modifierFlagsRaw: mods, deviceFlagsRaw: devBits) {
                swallowedKeyUpCodes.insert(code)
                modifierInterruptedByOtherKey = true
                pendingHandsFreeQuickStopKeyCode = nil
                if !isRepeat {
                    DispatchQueue.main.async { [weak self] in self?.onLiveActionToggle?() }
                }
                return nil
            }

            // 3. Toggle shortcut (e.g. Right ⌘ + Space or ⌥ + Space)
            if let tog = toggleBinding,
               tog.matchesCombo(keyCode: code, modifierFlagsRaw: mods, deviceFlagsRaw: devBits) {
                swallowedKeyUpCodes.insert(code)
                modifierInterruptedByOtherKey = true
                pendingHandsFreeQuickStopKeyCode = nil
                if !isRepeat {
                    DispatchQueue.main.async { [weak self] in self?.onToggle?() }
                }
                return nil // Swallow BEFORE Raycast / Spotlight!
            }

            // 4. Push-to-Talk combo shortcut
            if let ptt = pushToTalkBinding,
               ptt.matchesCombo(keyCode: code, modifierFlagsRaw: mods, deviceFlagsRaw: devBits) {
                swallowedKeyUpCodes.insert(code)
                modifierInterruptedByOtherKey = true
                if !isRepeat {
                    handlePTTComboDown()
                }
                return nil
            }

            // 5. Granola-style: holding Push-to-Talk or Voice Command modifier + pressing Space locks Hands-Free!
            //    Always verify the modifier is STILL physically held in the live CGEvent flags so plain Space can NEVER trigger this.
            if isPTTModifierHeld && code == 49,
               let ptt = pushToTalkBinding,
               ptt.isModifierOnly,
               mods != 0,
               Self.isModifierKeyPressed(keyCode: ptt.keyCode, cgFlags: cgFlags) {
                swallowedKeyUpCodes.insert(code)
                modifierInterruptedByOtherKey = true
                isPTTModifierHeld = false
                if !isRepeat {
                    DispatchQueue.main.async { [weak self] in self?.onToggle?() }
                }
                return nil
            }

            if isVoiceCommandModifierHeld && code == 49,
               let cmd = voiceCommandBinding,
               cmd.isModifierOnly,
               mods != 0,
               Self.isModifierKeyPressed(keyCode: cmd.keyCode, cgFlags: cgFlags) {
                swallowedKeyUpCodes.insert(code)
                modifierInterruptedByOtherKey = true
                isVoiceCommandModifierHeld = false
                if !isRepeat {
                    DispatchQueue.main.async { [weak self] in self?.onVoiceCommandToggle?() }
                }
                return nil
            }

            // Any other regular key cancels pending single-modifier tap detection
            if isToggleModifierHeld || isLiveActionModifierHeld || pendingHandsFreeQuickStopKeyCode != nil {
                modifierInterruptedByOtherKey = true
                pendingHandsFreeQuickStopKeyCode = nil
            }
            return Unmanaged.passUnretained(event)

        case .keyUp:
            if isPTTComboHeld, let ptt = pushToTalkBinding, !ptt.isModifierOnly, ptt.keyCode == code {
                handlePTTComboUp()
            }
            if swallowedKeyUpCodes.remove(code) != nil {
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .flagsChanged:
            let isPressed = Self.isModifierKeyPressed(keyCode: code, cgFlags: cgFlags)
            handleModifierKeyEvent(code: code, isPressed: isPressed)
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: - Carbon Fallback (when Accessibility not granted)

    private func updateCancelHotKey() {
        guard eventTap == nil else { return }
        if let ref = cancelHotKeyRef {
            UnregisterEventHotKey(ref)
            cancelHotKeyRef = nil
        }
        if (isDictationActive || isLiveActionActive), !isSuspended, let cancel = cancelBinding, !cancel.isModifierOnly {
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
                } else if hkID.id == GlobalHotkeyManager.voiceCommandHotKeyID {
                    if kind == UInt32(kEventHotKeyPressed) {
                        DispatchQueue.main.async { mgr.onVoiceCommandToggle?() }
                    }
                } else if hkID.id == GlobalHotkeyManager.liveActionHotKeyID {
                    if kind == UInt32(kEventHotKeyPressed) {
                        DispatchQueue.main.async { mgr.onLiveActionToggle?() }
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
            let code = event.keyCode
            let isPressed = Self.isModifierKeyPressed(keyCode: code, flags: event.modifierFlags)
            self.handleModifierKeyEvent(code: code, isPressed: isPressed)
        }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flagsHandler)
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            flagsHandler(event)
            return event
        }

        let keyDownHandler: (NSEvent) -> Void = { [weak self] _ in
            guard let self else { return }
            if self.isToggleModifierHeld || self.isLiveActionModifierHeld || self.pendingHandsFreeQuickStopKeyCode != nil {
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

    // MARK: - Shared State Machine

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

    private func handleModifierKeyEvent(code: UInt16, isPressed: Bool) {
        // Always release held-modifier flags when the key goes up so state can NEVER stick across mode transitions
        if !isPressed {
            if let ptt = pushToTalkBinding, ptt.isModifierOnly, ptt.keyCode == code, isPTTModifierHeld {
                isPTTModifierHeld = false
                if !isHandsFreeActive {
                    DispatchQueue.main.async { [weak self] in
                        self?.onPushToTalkStop?()
                    }
                }
            }
            if let cmd = voiceCommandBinding, cmd.isModifierOnly, cmd.keyCode == code, isVoiceCommandModifierHeld {
                isVoiceCommandModifierHeld = false
                if !isHandsFreeActive {
                    DispatchQueue.main.async { [weak self] in
                        self?.onVoiceCommandStop?()
                    }
                }
            }
        }

        // Optional modifier-only cancel shortcut while dictating or in Live Action Mode
        if (isDictationActive || isLiveActionActive), let cancel = cancelBinding, cancel.isModifierOnly, cancel.keyCode == code, isPressed {
            DispatchQueue.main.async { [weak self] in
                self?.onCancel?()
            }
            return
        }

        // 0. Granola-style quick single-modifier tap to finish Hands-Free dictation!
        //    e.g., started Hands-Free with Right ⌘+Space -> later tap Right ⌘ once to finish.
        //    Disabled while Live Action Mode is active so normal modifier presses never kill Live mode.
        if isHandsFreeActive && !isLiveActionActive && isHandsFreeQuickStopModifier(keyCode: code) {
            let now = ProcessInfo.processInfo.systemUptime
            if isPressed {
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

        // 1. Push-to-Talk standalone modifier (press only; release is already handled above)
        if let ptt = pushToTalkBinding, ptt.isModifierOnly, ptt.keyCode == code {
            if isPressed && !isPTTModifierHeld {
                isPTTModifierHeld = true
                DispatchQueue.main.async { [weak self] in
                    self?.onPushToTalkStart?()
                }
            }
            return
        }

        // 1b. Voice Command standalone modifier (hold-to-command, release to execute)
        if let cmd = voiceCommandBinding, cmd.isModifierOnly, cmd.keyCode == code {
            if isPressed && !isVoiceCommandModifierHeld {
                isVoiceCommandModifierHeld = true
                DispatchQueue.main.async { [weak self] in
                    self?.onVoiceCommandStart?()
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
            return
        }

        // 3. Live Action standalone modifier (triggers on clean release with no other key pressed)
        if let live = liveActionBinding, live.isModifierOnly, live.keyCode == code {
            if isPressed && !isLiveActionModifierHeld {
                isLiveActionModifierHeld = true
                modifierInterruptedByOtherKey = false
            } else if !isPressed && isLiveActionModifierHeld {
                isLiveActionModifierHeld = false
                let shouldToggle = !modifierInterruptedByOtherKey
                modifierInterruptedByOtherKey = false
                if shouldToggle {
                    DispatchQueue.main.async { [weak self] in
                        self?.onLiveActionToggle?()
                    }
                }
            }
        }
    }

    /// Returns true if `keyCode` is either the Push-to-Talk modifier OR a modifier used in `toggleBinding`
    /// (honoring side specificity: e.g., `Right ⌘ Space` finishes on `Right ⌘`, leaving `Left ⌘` alone).
    private func isHandsFreeQuickStopModifier(keyCode: UInt16) -> Bool {
        if let ptt = pushToTalkBinding, ptt.isModifierOnly, ptt.keyCode == keyCode {
            return true
        }
        if let cmd = voiceCommandBinding, matchesModifierOf(binding: cmd, keyCode: keyCode) {
            return true
        }
        if let tog = toggleBinding, matchesModifierOf(binding: tog, keyCode: keyCode) {
            return true
        }
        return false
    }

    private func matchesModifierOf(binding: HotkeyBinding, keyCode: UInt16) -> Bool {
        if binding.isModifierOnly && binding.keyCode == keyCode {
            return true
        }
        if let dev = binding.requiredDeviceModifierMask, dev != 0 {
            switch keyCode {
            case 54: return (dev & HotkeyBinding.rightCommandMask) != 0
            case 55: return (dev & HotkeyBinding.leftCommandMask) != 0
            case 61: return (dev & HotkeyBinding.rightOptionMask) != 0
            case 58: return (dev & HotkeyBinding.leftOptionMask) != 0
            case 62: return (dev & HotkeyBinding.rightControlMask) != 0
            case 59: return (dev & HotkeyBinding.leftControlMask) != 0
            case 60: return (dev & HotkeyBinding.rightShiftMask) != 0
            case 56: return (dev & HotkeyBinding.leftShiftMask) != 0
            default: return false
            }
        }
        let mods = binding.modifierFlagsRaw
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

    public static func isModifierKeyPressed(keyCode: UInt16, cgFlags: CGEventFlags) -> Bool {
        let raw = cgFlags.rawValue
        let hasDeviceSideBits = (raw & HotkeyBinding.allDeviceModifierMask) != 0
        switch keyCode {
        case 54: return hasDeviceSideBits ? (raw & HotkeyBinding.rightCommandMask) != 0 : cgFlags.contains(.maskCommand)
        case 55: return hasDeviceSideBits ? (raw & HotkeyBinding.leftCommandMask) != 0 : cgFlags.contains(.maskCommand)
        case 61: return hasDeviceSideBits ? (raw & HotkeyBinding.rightOptionMask) != 0 : cgFlags.contains(.maskAlternate)
        case 58: return hasDeviceSideBits ? (raw & HotkeyBinding.leftOptionMask) != 0 : cgFlags.contains(.maskAlternate)
        case 62: return hasDeviceSideBits ? (raw & HotkeyBinding.rightControlMask) != 0 : cgFlags.contains(.maskControl)
        case 59: return hasDeviceSideBits ? (raw & HotkeyBinding.leftControlMask) != 0 : cgFlags.contains(.maskControl)
        case 60: return hasDeviceSideBits ? (raw & HotkeyBinding.rightShiftMask) != 0 : cgFlags.contains(.maskShift)
        case 56: return hasDeviceSideBits ? (raw & HotkeyBinding.leftShiftMask) != 0 : cgFlags.contains(.maskShift)
        case 63: return cgFlags.contains(.maskSecondaryFn)
        default: return false
        }
    }

    public static func relevantModifierMask(from flags: NSEvent.ModifierFlags) -> UInt {
        flags.intersection([.command, .option, .control, .shift]).rawValue
    }

    public static func relevantModifierMask(from cgFlags: CGEventFlags) -> UInt {
        var mask: UInt = 0
        if cgFlags.contains(.maskShift)     { mask |= 1 << 17 }
        if cgFlags.contains(.maskControl)   { mask |= 1 << 18 }
        if cgFlags.contains(.maskAlternate) { mask |= 1 << 19 }
        if cgFlags.contains(.maskCommand)   { mask |= 1 << 20 }
        return mask
    }
}
