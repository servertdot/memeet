import Foundation
import CoreAudio
import AudioToolbox

/// Smoothly ducks macOS default output volume (e.g. down to 5%) during voice dictation
/// and reliably restores the exact previous volume when dictation finishes, cancels, or the app terminates.
///
/// Bluetooth / AirPods aware: when AirPods switch between A2DP (48 kHz music) and HFP/SCO
/// (24/16 kHz mic active), macOS can transiently swap output gain profiles. While ducked,
/// `SystemVolumeDucker` listens for a Bluetooth sample-rate transition and smoothly re-applies
/// the target ducked level without losing `savedVolume`, and verifies post-restore A2DP volume.
public final class SystemVolumeDucker: @unchecked Sendable {
    private let lock = NSLock()
    private let observerQueue = DispatchQueue(label: "com.memeet.volumeducker.observer", qos: .utility)

    private var isDucked = false
    private var savedDeviceID: AudioObjectID = kAudioObjectUnknown
    private var savedVolume: Float = 0
    private var targetDuckedVolume: Float = 0
    private var savedDeviceIsBluetooth = false
    private var generation: UInt64 = 0
    private var sampleRateListenerDeviceID: AudioObjectID = kAudioObjectUnknown
    private var sampleRateListener: AudioObjectPropertyListenerBlock?

    public init() {}

    deinit {
        restore()
    }

    /// Lowers the current default output device volume to `targetLevel` (default 0.03 = 3%)
    /// if the current volume is higher than `targetLevel`.
    public func duck(to targetLevel: Float = 0.03) {
        lock.lock()
        defer { lock.unlock() }
        if isDucked { return }

        guard let deviceID = Self.defaultOutputDeviceID(),
              let currentVolume = Self.getVolume(deviceID: deviceID) else {
            return
        }

        let clampedTarget = max(0.0, min(1.0, targetLevel))
        guard currentVolume > clampedTarget + 0.005 else {
            return // Already quieter than target; don't touch it
        }

        let isBT = Self.isBluetoothDevice(deviceID: deviceID)
        if Self.setVolume(clampedTarget, deviceID: deviceID) {
            generation &+= 1
            savedDeviceID = deviceID
            savedVolume = currentVolume
            targetDuckedVolume = clampedTarget
            savedDeviceIsBluetooth = isBT
            isDucked = true
            if isBT {
                installBluetoothSampleRateListenerLocked(deviceID: deviceID, expectedGeneration: generation)
            }
        }
    }

    /// Updates the ducked volume dynamically while already ducked without losing the original `savedVolume`.
    /// If not currently ducked, initiates ducking via `duck(to:)`.
    public func updateDuckLevel(to targetLevel: Float) {
        let clampedTarget = max(0.0, min(1.0, targetLevel))
        lock.lock()
        if !isDucked {
            lock.unlock()
            duck(to: clampedTarget)
            return
        }
        defer { lock.unlock() }
        let targetDevice = savedDeviceID != kAudioObjectUnknown
            ? savedDeviceID
            : (Self.defaultOutputDeviceID() ?? kAudioObjectUnknown)
        guard targetDevice != kAudioObjectUnknown else { return }
        let effectiveLevel = min(savedVolume, clampedTarget)
        targetDuckedVolume = effectiveLevel
        _ = Self.setVolume(effectiveLevel, deviceID: targetDevice)
    }

    /// Clears any saved pre-duck volume without altering the current volume.
    /// Call when the user explicitly sets/adjusts system volume by voice during Live Mode
    /// so exiting Live Mode preserves their requested volume instead of reverting it.
    public func abandonSavedRestore() {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        removeBluetoothSampleRateListenerLocked()
        isDucked = false
        savedDeviceID = kAudioObjectUnknown
        savedVolume = 0
        targetDuckedVolume = 0
        savedDeviceIsBluetooth = false
    }

    /// Restores the volume saved prior to `duck(to:)`. Safe to call multiple times.
    public func restore() {
        lock.lock()
        guard isDucked else {
            lock.unlock()
            return
        }

        generation &+= 1
        let restoreGen = generation
        removeBluetoothSampleRateListenerLocked()

        let targetDevice = savedDeviceID != kAudioObjectUnknown ? savedDeviceID : (Self.defaultOutputDeviceID() ?? kAudioObjectUnknown)
        let volumeToRestore = savedVolume
        let wasBT = savedDeviceIsBluetooth

        isDucked = false
        savedDeviceID = kAudioObjectUnknown
        savedVolume = 0
        targetDuckedVolume = 0
        savedDeviceIsBluetooth = false
        lock.unlock()

        if targetDevice != kAudioObjectUnknown {
            _ = Self.setVolume(volumeToRestore, deviceID: targetDevice)

            // When AirPods exit HFP back to A2DP ~300–500 ms after mic stop, macOS can revert
            // A2DP volume to the ducked level. Perform one guarded verification so audio returns cleanly.
            if wasBT {
                observerQueue.asyncAfter(deadline: .now() + 0.50) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let stillMatches = (!self.isDucked && self.generation == restoreGen)
                    self.lock.unlock()
                    guard stillMatches else { return }
                    if let current = Self.getVolume(deviceID: targetDevice),
                       abs(current - volumeToRestore) > 0.04 {
                        _ = Self.setVolume(volumeToRestore, deviceID: targetDevice)
                    }
                }
            }
        }
    }

    // MARK: - Bluetooth Profile Switch Stability

    private func installBluetoothSampleRateListenerLocked(deviceID: AudioObjectID, expectedGeneration: UInt64) {
        removeBluetoothSampleRateListenerLocked()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            // Wait ~100 ms for AirPods A2DP -> HFP volume handoff to settle, then re-apply duck ONCE
            self.observerQueue.asyncAfter(deadline: .now() + 0.10) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let shouldReapply = self.isDucked
                    && self.generation == expectedGeneration
                    && self.savedDeviceID == deviceID
                let desired = self.targetDuckedVolume
                self.lock.unlock()
                guard shouldReapply else { return }
                if let current = Self.getVolume(deviceID: deviceID), current > desired + 0.02 {
                    _ = Self.setVolume(desired, deviceID: deviceID)
                }
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(deviceID, &addr, observerQueue, block)
        if status == noErr {
            sampleRateListenerDeviceID = deviceID
            sampleRateListener = block
        }
    }

    private func removeBluetoothSampleRateListenerLocked() {
        guard let listener = sampleRateListener, sampleRateListenerDeviceID != kAudioObjectUnknown else {
            return
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(sampleRateListenerDeviceID, &addr, observerQueue, listener)
        sampleRateListener = nil
        sampleRateListenerDeviceID = kAudioObjectUnknown
    }

    // MARK: - Core Audio Helpers

    private static func isBluetoothDevice(deviceID: AudioObjectID) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func defaultOutputDeviceID() -> AudioObjectID? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    // FourCC 'vmvc' (kAudioHardwareServicePropertyVirtualMainVolume)
    private static let virtualMainVolumeSelector: AudioObjectPropertySelector = 0x766D7663

    private static func getVolume(deviceID: AudioObjectID) -> Float? {
        // 1. Prefer Virtual Main Volume (works across speakers, AirPods, USB audio)
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: virtualMainVolumeSelector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &virtualAddr) {
            var vol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(deviceID, &virtualAddr, 0, nil, &size, &vol) == noErr {
                return vol
            }
        }

        // 2. Fallback to per-channel scalar volume (channel 1 or master 0)
        for ch: UInt32 in [0, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            if AudioObjectHasProperty(deviceID, &addr) {
                var vol: Float32 = 0
                var size = UInt32(MemoryLayout<Float32>.size)
                if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr {
                    return vol
                }
            }
        }
        return nil
    }

    private static func setVolume(_ volume: Float, deviceID: AudioObjectID) -> Bool {
        var vol = Float32(max(0.0, min(1.0, volume)))
        let size = UInt32(MemoryLayout<Float32>.size)

        // 1. Prefer Virtual Main Volume
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: virtualMainVolumeSelector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &virtualAddr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &virtualAddr, &settable) == noErr, settable.boolValue {
                return AudioObjectSetPropertyData(deviceID, &virtualAddr, 0, nil, size, &vol) == noErr
            }
        }

        // 2. Fallback to master / L+R channels
        var success = false
        for ch: UInt32 in [0, 1, 2] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            var settable: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &addr),
               AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
               settable.boolValue {
                if AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &vol) == noErr {
                    success = true
                }
            }
        }
        return success
    }
}
