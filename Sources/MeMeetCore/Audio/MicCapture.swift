import Foundation
@preconcurrency import AVFoundation
import CoreAudio
import Accelerate

public enum MicCaptureError: LocalizedError {
    case permissionDenied
    case formatCreationFailed
    case converterCreationFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Нет доступа к микрофону. Разрешите доступ в Системных настройках."
        case .formatCreationFailed: return "Не удалось создать аудиоформат 16 kHz mono."
        case .converterCreationFailed: return "Не удалось инициализировать аудио-конвертер."
        }
    }
}

/// Captures microphone audio as 16 kHz mono Float32 and automatically recovers
/// when the macOS input device / sample rate changes mid-recording (e.g., connecting or removing AirPods).
public final class MicCapture: @unchecked Sendable {
    public static let targetSampleRate: Double = 16_000

    private let controlQueue = DispatchQueue(label: "com.memeet.mic.control", qos: .userInteractive)
    private var engine = AVAudioEngine()
    private var shouldBeRunning = false
    private var barHistory: [Float] = Array(repeating: 0.08, count: 9)

    private var configObserver: NSObjectProtocol?
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var pendingRestartWorkItem: DispatchWorkItem?

    public var onAudioChunk: (([Float]) -> Void)?
    public var onWaveformBars: (([Float]) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestAccess() async -> Bool {
        switch authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    public func start() throws {
        try controlQueue.sync {
            if shouldBeRunning && engine.isRunning { return }
            shouldBeRunning = true
            installRouteChangeObserversLocked()
            do {
                try startEngineLocked()
            } catch {
                shouldBeRunning = false
                removeRouteChangeObserversLocked()
                throw error
            }
        }
    }

    public func stop() {
        controlQueue.sync {
            shouldBeRunning = false
            pendingRestartWorkItem?.cancel()
            pendingRestartWorkItem = nil
            removeRouteChangeObserversLocked()
            teardownEngineLocked()
            barHistory = Array(repeating: 0.08, count: 9)
        }
    }

    // MARK: - Engine Setup & Hot-Swap Recovery

    private func startEngineLocked() throws {
        teardownEngineLocked()
        engine = AVAudioEngine()

        // Re-bind configuration change observer to the fresh AVAudioEngine instance
        if let old = configObserver {
            NotificationCenter.default.removeObserver(old)
            configObserver = nil
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleRestart(delay: 0.30, attempt: 1)
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw MicCaptureError.formatCreationFailed
        }

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw MicCaptureError.formatCreationFailed
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw MicCaptureError.converterCreationFailed
        }

        inputNode.removeTap(onBus: 0)
        let tapBufferSize: AVAudioFrameCount = 2048

        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: inputFormat) { [weak self] buffer, _ in
            guard let self, buffer.frameLength > 0 else { return }
            let ratio = Self.targetSampleRate / inputFormat.sampleRate
            let outCapacity = max(1, AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64))
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }

            var provided = false
            var convError: NSError?
            let status = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard status != .error, convError == nil,
                  let chData = outBuffer.floatChannelData?[0],
                  outBuffer.frameLength > 0 else {
                return
            }

            let count = Int(outBuffer.frameLength)
            let samples = Array(UnsafeBufferPointer(start: chData, count: count))
            self.emitWaveform(samples: samples)
            self.onAudioChunk?(samples)
        }

        engine.prepare()
        try engine.start()
    }

    private func teardownEngineLocked() {
        if engine.isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        } else {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.reset()
    }

    private func installRouteChangeObserversLocked() {
        guard defaultInputListener == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // AirPods Bluetooth SCO switch triggers rapid device transitions; debounce ~350ms
            self?.scheduleRestart(delay: 0.35, attempt: 1)
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            controlQueue,
            block
        )
        if status == noErr {
            defaultInputListener = block
        }
    }

    private func removeRouteChangeObserversLocked() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        if let listener = defaultInputListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                controlQueue,
                listener
            )
            defaultInputListener = nil
        }
    }

    private func scheduleRestart(delay: TimeInterval, attempt: Int) {
        controlQueue.async { [weak self] in
            guard let self, self.shouldBeRunning else { return }
            self.pendingRestartWorkItem?.cancel()

            let item = DispatchWorkItem { [weak self] in
                guard let self, self.shouldBeRunning else { return }
                do {
                    try self.startEngineLocked()
                } catch {
                    // During AirPods HFP/SCO negotiation the input format can momentarily be 0 Hz; retry cleanly
                    if attempt < 5 {
                        self.scheduleRestart(delay: 0.45, attempt: attempt + 1)
                    }
                }
            }
            self.pendingRestartWorkItem = item
            self.controlQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func emitWaveform(samples: [Float]) {
        guard !samples.isEmpty else { return }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        let db = 20.0 * log10f(max(rms, 1e-5))
        let normalized = max(0.0, min(1.0, (db + 52.0) / 38.0))
        let shaped = powf(normalized, 0.85)

        let barCount = 9
        let step = max(1, samples.count / barCount)
        var nextBars = [Float](repeating: 0.12, count: barCount)
        for i in 0..<barCount {
            let start = min(i * step, samples.count - 1)
            let end = min(start + step, samples.count)
            var subRms: Float = rms
            if end > start {
                samples[start..<end].withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        vDSP_rmsqv(base, 1, &subRms, vDSP_Length(ptr.count))
                    }
                }
            }
            let subDb = 20.0 * log10f(max(subRms, 1e-5))
            let subNorm = max(0.0, min(1.0, (subDb + 52.0) / 38.0))
            let centerDist = abs(Float(i) - Float(barCount - 1) / 2.0) / (Float(barCount - 1) / 2.0)
            let envelope = 1.0 - 0.35 * centerDist
            let target = max(0.14, min(1.0, (0.45 * shaped + 0.55 * subNorm) * envelope))
            nextBars[i] = barHistory[i] * 0.42 + target * 0.58
        }
        barHistory = nextBars
        onWaveformBars?(nextBars)
    }
}
