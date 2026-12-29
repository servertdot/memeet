import Foundation
import CoreAudio
import AudioToolbox

/// Smoothly ducks macOS default output volume (e.g. down to 3%) during voice dictation
/// and reliably restores the exact previous volume when dictation finishes, cancels, or the app terminates.
public final class SystemVolumeDucker: @unchecked Sendable {
    private let lock = NSLock()
    private var isDucked = false
    private var savedDeviceID: AudioObjectID = kAudioObjectUnknown
    private var savedVolume: Float = 0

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

        if Self.setVolume(clampedTarget, deviceID: deviceID) {
            savedDeviceID = deviceID
            savedVolume = currentVolume
            isDucked = true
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
        _ = Self.setVolume(effectiveLevel, deviceID: targetDevice)
    }

    /// Clears any saved pre-duck volume without altering the current volume.
    /// Call when the user explicitly sets/adjusts system volume by voice during Live Mode
    /// so exiting Live Mode preserves their requested volume instead of reverting it.
    public func abandonSavedRestore() {
        lock.lock()
        defer { lock.unlock() }
        isDucked = false
        savedDeviceID = kAudioObjectUnknown
        savedVolume = 0
    }

    /// Restores the volume saved prior to `duck(to:)`. Safe to call multiple times.
    public func restore() {
        lock.lock()
        defer { lock.unlock() }
        guard isDucked else { return }

        let targetDevice = savedDeviceID != kAudioObjectUnknown ? savedDeviceID : (Self.defaultOutputDeviceID() ?? kAudioObjectUnknown)
        if targetDevice != kAudioObjectUnknown {
            _ = Self.setVolume(savedVolume, deviceID: targetDevice)
        }
        isDucked = false
        savedDeviceID = kAudioObjectUnknown
        savedVolume = 0
    }

    // MARK: - Core Audio Helpers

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
