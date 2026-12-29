import Foundation
import CoreAudio
import AudioToolbox
import AppKit
@preconcurrency import AVFoundation
import Accelerate

public enum SystemAudioTapError: LocalizedError {
    case unsupportedOS
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case formatUnavailable(OSStatus)
    case ioProcFailed(OSStatus)
    case startFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return L10n.tr(
                "System audio capture requires macOS 14.2 or later.",
                ru: "Захват системного звука требует macOS 14.2 или новее."
            )
        case .tapCreationFailed(let s):
            return L10n.tr(
                "Failed to create Core Audio Process Tap (OSStatus \(s)). Check System Audio Recording permission in System Settings.",
                ru: "Не удалось создать Core Audio Process Tap (OSStatus \(s)). Проверьте разрешение System Audio Recording в Системных настройках."
            )
        case .aggregateCreationFailed(let s):
            return L10n.tr(
                "Failed to create aggregate audio device (OSStatus \(s)).",
                ru: "Не удалось создать агрегатное аудиоустройство (OSStatus \(s))."
            )
        case .formatUnavailable(let s):
            return L10n.tr(
                "Failed to read system audio stream format (OSStatus \(s)).",
                ru: "Не удалось прочитать аудиоформат системного потока (OSStatus \(s))."
            )
        case .ioProcFailed(let s):
            return L10n.tr(
                "Failed to attach system audio IO handler (OSStatus \(s)).",
                ru: "Не удалось подключить обработчик системного аудио (OSStatus \(s))."
            )
        case .startFailed(let s):
            return L10n.tr(
                "Failed to start system audio capture (OSStatus \(s)).",
                ru: "Не удалось запустить захват системного звука (OSStatus \(s))."
            )
        }
    }
}

/// Captures system audio (remote meeting participants) natively on macOS 14.2+
/// using Core Audio Process Taps — no virtual audio driver (BlackHole) and no Screen Recording permission needed.
public final class SystemAudioTap: @unchecked Sendable {
    public static let targetSampleRate: Double = 16_000

    public var onAudioChunk: (([Float]) -> Void)?
    public var onLevel: ((Float) -> Void)?

    private let targetAppsLock = NSLock()
    private var _targetAppBundleIds: Set<String> = []

    /// Optional set of target application bundle IDs to capture exclusively.
    /// When empty, captures global system audio (excluding MeMeet itself).
    /// When non-empty, resolves matching running processes and uses a per-process mixdown tap,
    /// cleanly falling back to the global tap if none of the target apps are currently running.
    public var targetAppBundleIds: Set<String> {
        get {
            targetAppsLock.lock()
            defer { targetAppsLock.unlock() }
            return _targetAppBundleIds
        }
        set {
            targetAppsLock.lock()
            _targetAppBundleIds = newValue
            targetAppsLock.unlock()
        }
    }

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.memeet.systemtap", qos: .userInteractive)
    private let controlQueue = DispatchQueue(label: "com.memeet.systemtap.control", qos: .userInitiated)

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false
    private var shouldBeRunning = false
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var pendingRestartWorkItem: DispatchWorkItem?

    private var sourceFormat: AudioStreamBasicDescription = AudioStreamBasicDescription()
    private var converter: AVAudioConverter?
    private var avInputFormat: AVAudioFormat?
    private var avOutputFormat: AVAudioFormat?
    private var smoothedLevel: Float = 0

    public init() {}

    deinit {
        stop()
    }

    public func start() throws {
        guard #available(macOS 14.2, *) else {
            throw SystemAudioTapError.unsupportedOS
        }

        lock.lock()
        defer { lock.unlock() }
        if isRunning { return }
        shouldBeRunning = true
        installOutputDeviceListenerLocked()
        do {
            try startTapLocked()
        } catch {
            shouldBeRunning = false
            removeOutputDeviceListenerLocked()
            throw error
        }
    }

    @available(macOS 14.2, *)
    private func startTapLocked() throws {
        // 1. Build tap description: per-app mixdown when targetAppBundleIds match running processes,
        //    otherwise fall back cleanly to global tap excluding our own process.
        var excludedProcesses: [AudioObjectID] = []
        if let ownObj = Self.translatePIDToAudioObject(pid: getpid()) {
            excludedProcesses.append(ownObj)
        }

        let selectedBundleIds = targetAppBundleIds
        let includedProcessObjects = Self.resolveAudioObjects(forBundleIds: selectedBundleIds)

        let tapUUID = UUID()
        var createdTapID: AudioObjectID = kAudioObjectUnknown
        var tapStatus: OSStatus = noErr

        if !includedProcessObjects.isEmpty {
            let filteredDesc = CATapDescription(stereoMixdownOfProcesses: includedProcessObjects)
            filteredDesc.name = "MeMeet System Audio Tap"
            filteredDesc.isPrivate = true
            filteredDesc.muteBehavior = .unmuted
            filteredDesc.uuid = tapUUID
            tapStatus = AudioHardwareCreateProcessTap(filteredDesc, &createdTapID)
        }

        if includedProcessObjects.isEmpty || tapStatus != noErr || createdTapID == kAudioObjectUnknown {
            let globalDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
            globalDesc.name = "MeMeet System Audio Tap"
            globalDesc.isPrivate = true
            globalDesc.muteBehavior = .unmuted
            globalDesc.uuid = tapUUID
            createdTapID = kAudioObjectUnknown
            tapStatus = AudioHardwareCreateProcessTap(globalDesc, &createdTapID)
        }

        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw SystemAudioTapError.tapCreationFailed(tapStatus)
        }
        self.tapID = createdTapID

        do {
            // 2. Read native tap stream format
            var asbd = AudioStreamBasicDescription()
            var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var formatAddr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let fmtStatus = AudioObjectGetPropertyData(createdTapID, &formatAddr, 0, nil, &propSize, &asbd)
            guard fmtStatus == noErr, asbd.mSampleRate > 0 else {
                throw SystemAudioTapError.formatUnavailable(fmtStatus)
            }
            self.sourceFormat = asbd

            // Prepare mono Float32 source -> 16 kHz mono Float32 converter
            guard let monoIn = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: asbd.mSampleRate,
                channels: 1,
                interleaved: false
            ), let targetOut = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Self.targetSampleRate,
                channels: 1,
                interleaved: false
            ), let conv = AVAudioConverter(from: monoIn, to: targetOut) else {
                throw SystemAudioTapError.formatUnavailable(-1)
            }
            self.avInputFormat = monoIn
            self.avOutputFormat = targetOut
            self.converter = conv

            // 3. Create a private aggregate device bound to the process tap
            let aggUID = "com.servertdot.memeet.tap.\(UUID().uuidString)"
            let aggDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey as String: "MeMeet Tap Aggregate",
                kAudioAggregateDeviceUIDKey as String: aggUID,
                kAudioAggregateDeviceIsPrivateKey as String: true,
                kAudioAggregateDeviceIsStackedKey as String: false,
                kAudioAggregateDeviceTapAutoStartKey as String: true,
                kAudioAggregateDeviceTapListKey as String: [
                    [
                        kAudioSubTapDriftCompensationKey as String: true,
                        kAudioSubTapUIDKey as String: tapUUID.uuidString
                    ]
                ]
            ]

            var aggID: AudioObjectID = kAudioObjectUnknown
            let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
            guard aggStatus == noErr, aggID != kAudioObjectUnknown else {
                throw SystemAudioTapError.aggregateCreationFailed(aggStatus)
            }
            self.aggregateDeviceID = aggID

            // 4. Attach IOProc block to receive system audio frames
            var procID: AudioDeviceIOProcID?
            let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, ioQueue) { [weak self] _, inInputData, _, _, _ in
                self?.processInputBufferList(inInputData)
            }
            guard ioStatus == noErr, let procID else {
                throw SystemAudioTapError.ioProcFailed(ioStatus)
            }
            self.ioProcID = procID

            // 5. Start aggregate device
            let startStatus = AudioDeviceStart(aggID, procID)
            guard startStatus == noErr else {
                throw SystemAudioTapError.startFailed(startStatus)
            }

            isRunning = true
        } catch {
            cleanupLocked()
            throw error
        }
    }

    public func stop() {
        lock.lock()
        shouldBeRunning = false
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        removeOutputDeviceListenerLocked()
        cleanupLocked()
        lock.unlock()
    }

    private func installOutputDeviceListenerLocked() {
        guard defaultOutputListener == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleTapRestart(delay: 0.45, attempt: 1)
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            controlQueue,
            block
        )
        if status == noErr {
            defaultOutputListener = block
        }
    }

    private func removeOutputDeviceListenerLocked() {
        if let listener = defaultOutputListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                controlQueue,
                listener
            )
            defaultOutputListener = nil
        }
    }

    private func scheduleTapRestart(delay: TimeInterval, attempt: Int) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.shouldBeRunning else {
                self.lock.unlock()
                return
            }
            self.pendingRestartWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                guard self.shouldBeRunning else { return }
                self.cleanupLocked()
                if #available(macOS 14.2, *) {
                    do {
                        try self.startTapLocked()
                    } catch {
                        if attempt < 4 {
                            self.scheduleTapRestart(delay: 0.5, attempt: attempt + 1)
                        }
                    }
                }
            }
            self.pendingRestartWorkItem = item
            self.lock.unlock()
            self.controlQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func cleanupLocked() {
        if aggregateDeviceID != kAudioObjectUnknown {
            if let procID = ioProcID {
                _ = AudioDeviceStop(aggregateDeviceID, procID)
                _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
                ioProcID = nil
            }
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = kAudioObjectUnknown
        }
        converter = nil
        avInputFormat = nil
        avOutputFormat = nil
        isRunning = false
        smoothedLevel = 0
    }

    private func processInputBufferList(_ inputPtr: UnsafePointer<AudioBufferList>) {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputPtr))
        guard !bufferList.isEmpty else { return }

        // Downmix to mono Float32 at native tap sample rate
        var mono: [Float] = []

        if bufferList.count == 1 {
            let buf = bufferList[0]
            guard let mData = buf.mData, buf.mDataByteSize > 0 else { return }
            let channels = max(1, Int(buf.mNumberChannels))
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = totalFloats / channels
            guard frameCount > 0 else { return }

            let ptr = mData.assumingMemoryBound(to: Float.self)
            if channels == 1 {
                mono = Array(UnsafeBufferPointer(start: ptr, count: frameCount))
            } else {
                mono = [Float](repeating: 0, count: frameCount)
                let scale = 1.0 / Float(channels)
                for f in 0..<frameCount {
                    var sum: Float = 0
                    let base = f * channels
                    for c in 0..<channels {
                        sum += ptr[base + c]
                    }
                    mono[f] = sum * scale
                }
            }
        } else {
            // Non-interleaved multi-buffer (one buffer per channel)
            let first = bufferList[0]
            let frameCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            guard frameCount > 0 else { return }
            mono = [Float](repeating: 0, count: frameCount)
            var validChannels = 0
            for buf in bufferList {
                guard let mData = buf.mData else { continue }
                let count = min(frameCount, Int(buf.mDataByteSize) / MemoryLayout<Float>.size)
                guard count > 0 else { continue }
                let ptr = mData.assumingMemoryBound(to: Float.self)
                vDSP_vadd(mono, 1, ptr, 1, &mono, 1, vDSP_Length(count))
                validChannels += 1
            }
            if validChannels > 1 {
                var div = Float(validChannels)
                vDSP_vsdiv(mono, 1, &div, &mono, 1, vDSP_Length(frameCount))
            }
        }

        guard !mono.isEmpty else { return }

        // Resample to 16 kHz mono Float32
        guard let resampled = resampleTo16k(mono), !resampled.isEmpty else { return }

        // Compute normalized RMS level for live UI meter
        var rms: Float = 0
        vDSP_rmsqv(resampled, 1, &rms, vDSP_Length(resampled.count))
        let db = 20.0 * log10f(max(rms, 1e-5))
        let norm = max(0.0, min(1.0, (db + 54.0) / 40.0))
        smoothedLevel = smoothedLevel * 0.45 + norm * 0.55

        onLevel?(smoothedLevel)
        onAudioChunk?(resampled)
    }

    private func resampleTo16k(_ mono: [Float]) -> [Float]? {
        guard let inFmt = avInputFormat, let outFmt = avOutputFormat, let converter else {
            return nil
        }
        if abs(inFmt.sampleRate - Self.targetSampleRate) < 1.0 {
            return mono
        }

        let inFrames = AVAudioFrameCount(mono.count)
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: inFrames) else { return nil }
        inBuf.frameLength = inFrames
        if let dst = inBuf.floatChannelData?[0] {
            mono.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    dst.update(from: base, count: mono.count)
                }
            }
        }

        let ratio = Self.targetSampleRate / inFmt.sampleRate
        let outCapacity = max(1, AVAudioFrameCount(Double(inFrames) * ratio + 64))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCapacity) else { return nil }

        var provided = false
        var convError: NSError?
        let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inBuf
        }

        guard status != .error, convError == nil,
              let ch = outBuf.floatChannelData?[0],
              outBuf.frameLength > 0 else {
            return nil
        }
        return Array(UnsafeBufferPointer(start: ch, count: Int(outBuf.frameLength)))
    }

    private static func resolveAudioObjects(forBundleIds bundleIds: Set<String>) -> [AudioObjectID] {
        guard !bundleIds.isEmpty else { return [] }
        let ownPID = getpid()
        var seen = Set<AudioObjectID>()
        var result: [AudioObjectID] = []

        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated,
                  app.processIdentifier != ownPID,
                  let bid = app.bundleIdentifier,
                  !bid.isEmpty else {
                continue
            }
            let matches = bundleIds.contains(bid) || bundleIds.contains { target in
                bid.hasPrefix("\(target).helper") || bid.hasPrefix("\(target).Helper")
            }
            guard matches else { continue }
            if let objID = translatePIDToAudioObject(pid: app.processIdentifier),
               seen.insert(objID).inserted {
                result.append(objID)
            }
        }
        return result
    }

    private static func translatePIDToAudioObject(pid: pid_t) -> AudioObjectID? {
        var mutablePid = pid
        var objID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePid,
            &size,
            &objID
        )
        guard status == noErr, objID != kAudioObjectUnknown else { return nil }
        return objID
    }
}
