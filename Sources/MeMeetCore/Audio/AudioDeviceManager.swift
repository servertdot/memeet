import Foundation
import CoreAudio
import AppKit

public struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    public let id: UInt32 // AudioDeviceID
    public let uid: String
    public let name: String
    public let isDefault: Bool

    public init(id: UInt32, uid: String, name: String, isDefault: Bool) {
        self.id = id
        self.uid = uid
        self.name = name
        self.isDefault = isDefault
    }
}

public struct RunningAudioApp: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { bundleId }
    public let pid: Int32
    public let bundleId: String
    public let name: String
    public let isLikelyMeetingApp: Bool

    public init(pid: Int32, bundleId: String, name: String, isLikelyMeetingApp: Bool) {
        self.pid = pid
        self.bundleId = bundleId
        self.name = name
        self.isLikelyMeetingApp = isLikelyMeetingApp
    }
}

public enum AudioDeviceManager {
    public static let likelyMeetingAppBundleIds: Set<String> = [
        "us.zoom.xos",
        "com.google.Chrome",
        "company.thebrowser.Browser",
        "com.apple.Safari",
        "com.tinyspeck.slackmacgap",
        "ru.keepcoder.Telegram",
        "com.hnc.Discord",
        "com.microsoft.teams2",
        "com.apple.FaceTime",
        "org.mozilla.firefox",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "com.webex.meetingmanager",
        "com.skype.skype",
        "com.loom.desktop"
    ]

    public static func listInputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        guard count > 0 else { return [] }

        var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        let getStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard getStatus == noErr else { return [] }

        let defaultID = defaultInputDeviceID()
        var devices: [AudioInputDevice] = []
        devices.reserveCapacity(deviceIDs.count)

        for devID in deviceIDs where devID != kAudioObjectUnknown {
            guard inputChannelCount(for: devID) > 0 else { continue }
            guard let uid = stringProperty(kAudioDevicePropertyDeviceUID, deviceID: devID),
                  !uid.isEmpty else {
                continue
            }

            let rawName = stringProperty(kAudioObjectPropertyName, deviceID: devID)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty ? uid : rawName

            if isOwnAggregateTapDevice(uid: uid, name: name) {
                continue
            }

            devices.append(
                AudioInputDevice(
                    id: devID,
                    uid: uid,
                    name: name,
                    isDefault: defaultID == devID
                )
            )
        }

        devices.sort { lhs, rhs in
            if lhs.isDefault != rhs.isDefault {
                return lhs.isDefault && !rhs.isDefault
            }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.uid < rhs.uid
        }

        return devices
    }

    public static func defaultInputDeviceUID() -> String? {
        guard let devID = defaultInputDeviceID() else { return nil }
        return stringProperty(kAudioDevicePropertyDeviceUID, deviceID: devID)
    }

    public static func deviceID(forUID uid: String) -> UInt32? {
        guard !uid.isEmpty else { return nil }
        return listInputDevices().first(where: { $0.uid == uid })?.id
    }

    /// Returns true if the resolved input device (explicit `uid` or current System Default Input)
    /// uses Bluetooth Classic / BLE transport (e.g. AirPods, Bluetooth headsets).
    public static func isInputDeviceBluetooth(uid: String? = nil) -> Bool {
        let resolvedID: AudioDeviceID
        if let uid, !uid.isEmpty, let explicitID = deviceID(forUID: uid) {
            resolvedID = explicitID
        } else {
            resolvedID = defaultInputDeviceID() ?? AudioDeviceID(kAudioObjectUnknown)
        }
        guard resolvedID != kAudioObjectUnknown else { return false }

        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(resolvedID, &addr, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    public static func listRunningAppsForAudioFilter() -> [RunningAudioApp] {
        let ownPID = getpid()
        let ownBundleId = Bundle.main.bundleIdentifier

        var seenBundleIds = Set<String>()
        var apps: [RunningAudioApp] = []

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular else { continue }
            guard !app.isTerminated else { continue }
            guard app.processIdentifier != ownPID else { continue }
            guard let bundleId = app.bundleIdentifier, !bundleId.isEmpty else { continue }
            if let ownBundleId, bundleId == ownBundleId { continue }
            if bundleId.lowercased().hasPrefix("com.servertdot.memeet") { continue }
            guard seenBundleIds.insert(bundleId).inserted else { continue }

            let trimmedName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = trimmedName.isEmpty ? bundleId : trimmedName
            let isLikely = likelyMeetingAppBundleIds.contains(bundleId)

            apps.append(
                RunningAudioApp(
                    pid: app.processIdentifier,
                    bundleId: bundleId,
                    name: displayName,
                    isLikelyMeetingApp: isLikely
                )
            )
        }

        apps.sort { lhs, rhs in
            if lhs.isLikelyMeetingApp != rhs.isLikelyMeetingApp {
                return lhs.isLikelyMeetingApp && !rhs.isLikelyMeetingApp
            }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.bundleId < rhs.bundleId
        }

        return apps
    }

    // MARK: - Private CoreAudio Helpers

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = kAudioObjectUnknown
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &devID
        )
        guard status == noErr, devID != kAudioObjectUnknown else { return nil }
        return devID
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize > 0 else { return 0 }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        let getStatus = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPtr)
        guard getStatus == noErr else { return 0 }

        let bufferListPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPtr)
        var totalChannels = 0
        for buffer in buffers {
            totalChannels += Int(buffer.mNumberChannels)
        }
        return totalChannels
    }

    private static func stringProperty(
        _ selector: AudioObjectPropertySelector,
        deviceID: AudioDeviceID
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &value)
        guard status == noErr, let cfStr = value?.takeRetainedValue() else { return nil }
        return cfStr as String
    }

    private static func isOwnAggregateTapDevice(uid: String, name: String) -> Bool {
        let lowerUID = uid.lowercased()
        let lowerName = name.lowercased()
        return lowerUID.hasPrefix("com.servertdot.memeet.tap.")
            || lowerUID.contains("memeet.tap")
            || lowerName == "memeet tap aggregate"
    }
}
