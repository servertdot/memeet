import Foundation
@preconcurrency import AVFoundation
import CoreAudio
import AudioToolbox
import Accelerate

public enum MicCaptureError: LocalizedError {
    case permissionDenied
    case formatCreationFailed
    case converterCreationFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return L10n.tr(
                "Microphone access denied. Enable it in System Settings.",
                ru: "Нет доступа к микрофону. Разрешите доступ в Системных настройках."
            )
        case .formatCreationFailed:
            return L10n.tr(
                "Failed to create 16 kHz mono audio format.",
                ru: "Не удалось создать аудиоформат 16 kHz mono."
            )
        case .converterCreationFailed:
            return L10n.tr(
                "Failed to initialize audio converter.",
                ru: "Не удалось инициализировать аудио-конвертер."
            )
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
    private var barHistory: [Float] = Array(repeating: 0.04, count: 9)
    private var prevBandEnergy: [Float] = Array(repeating: 0.0, count: 9)

    private var configObserver: NSObjectProtocol?
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var pendingRestartWorkItem: DispatchWorkItem?
    private let fftLog2n: vDSP_Length = 8 // 256-point FFT @ 16 kHz -> 62.5 Hz per bin
    private var fftSetup: FFTSetup?

    private let preprocessorLock = NSLock()
    private var _audioPreprocessor: (([Float]) -> [Float])?

    private let deviceLock = NSLock()
    private var _preferredDeviceUID: String?

    /// Optional preferred CoreAudio input device UID (nil = system default).
    /// Applied before reading input format / starting the engine, falling back
    /// gracefully to the default input device if unavailable or unplugged.
    public var preferredDeviceUID: String? {
        get {
            deviceLock.lock()
            defer { deviceLock.unlock() }
            return _preferredDeviceUID
        }
        set {
            deviceLock.lock()
            _preferredDeviceUID = newValue
            deviceLock.unlock()
        }
    }

    /// Optional real-time 16 kHz audio preprocessor (e.g., Live Mode Acoustic Echo Canceller)
    /// applied before both waveform visualization and ASR streaming.
    public var audioPreprocessor: (([Float]) -> [Float])? {
        get {
            preprocessorLock.lock()
            defer { preprocessorLock.unlock() }
            return _audioPreprocessor
        }
        set {
            preprocessorLock.lock()
            _audioPreprocessor = newValue
            preprocessorLock.unlock()
        }
    }

    public var onAudioChunk: (([Float]) -> Void)?
    public var onWaveformBars: (([Float]) -> Void)?

    public init() {
        self.fftSetup = vDSP_create_fftsetup(fftLog2n, FFTRadix(kFFTRadix2))
    }

    deinit {
        stop()
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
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

        var activeInputNode = engine.inputNode
        var boundPreferredDevice = false
        if let uid = preferredDeviceUID,
           !uid.isEmpty,
           var devID = AudioDeviceManager.deviceID(forUID: uid),
           let audioUnit = activeInputNode.audioUnit {
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            boundPreferredDevice = (status == noErr)
        }

        var candidateFormat = activeInputNode.outputFormat(forBus: 0)
        if boundPreferredDevice && (candidateFormat.sampleRate <= 0 || candidateFormat.channelCount == 0) {
            // Preferred device became unavailable mid-bind; gracefully fall back to system default input
            teardownEngineLocked()
            engine = AVAudioEngine()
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
            activeInputNode = engine.inputNode
            candidateFormat = activeInputNode.outputFormat(forBus: 0)
        }

        let inputNode = activeInputNode
        let inputFormat = candidateFormat
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw MicCaptureError.formatCreationFailed
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw MicCaptureError.converterCreationFailed
        }

        inputNode.removeTap(onBus: 0)
        // 1024 frames @ 48 kHz ~= 21ms (~47 FPS) for ultra-snappy, lively HUD waveform motion
        let tapBufferSize: AVAudioFrameCount = 1024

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
            let rawSamples = Array(UnsafeBufferPointer(start: chData, count: count))
            let samples: [Float]
            if let processor = self.audioPreprocessor {
                samples = processor(rawSamples)
                guard !samples.isEmpty else { return }
            } else {
                samples = rawSamples
            }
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
        let barCount = 9

        // Overall loudness gate so quiet background noise stays near tiny idle dots
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        let overallDb = 20.0 * log10f(max(rms, 1e-6))
        let speechGate = max(0.0, min(1.0, (overallDb + 48.0) / 26.0))

        // Compute 256-point real FFT magnitudes across the latest window for genuine per-band voice motion
        let n = 256
        let halfN = n / 2
        var bandTargets = [Float](repeating: 0.0, count: barCount)

        if let setup = fftSetup, samples.count >= 64 {
            var windowed = [Float](repeating: 0, count: n)
            let copyCount = min(n, samples.count)
            let startOffset = samples.count - copyCount
            for i in 0..<copyCount {
                // Hann window for clean spectral separation
                let w = 0.5 * (1.0 - cosf(2.0 * .pi * Float(i) / Float(max(1, copyCount - 1))))
                windowed[i] = samples[startOffset + i] * w
            }

            var real = [Float](repeating: 0, count: halfN)
            var imag = [Float](repeating: 0, count: halfN)
            var mags = [Float](repeating: 0, count: halfN)

            real.withUnsafeMutableBufferPointer { rPtr in
                imag.withUnsafeMutableBufferPointer { iPtr in
                    var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    windowed.withUnsafeBytes { raw in
                        let cPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(setup, &split, 1, fftLog2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(halfN))
                }
            }

            // Map 9 symmetric speech formant bands (center = strong vocal formants 250-1500Hz, outer = harmonics/sibilants)
            // Bin width = 16000 / 256 = 62.5 Hz
            let bandBins: [ClosedRange<Int>] = [
                36...60, // outer left: sibilants / air (2250-3750 Hz)
                22...35, // mid-high (1375-2187 Hz)
                12...21, // upper vocal formants (750-1312 Hz)
                6...11,  // core vowel formants (375-687 Hz)
                2...6,   // fundamental + low formant (125-375 Hz) - center bar
                8...15,  // core vowel formants (500-937 Hz)
                16...26, // presence (1000-1625 Hz)
                27...42, // consonants (1687-2625 Hz)
                43...68  // outer right: crisp highs (2687-4250 Hz)
            ]

            for i in 0..<barCount {
                let range = bandBins[i]
                var bandEnergy: Float = 0
                for b in range where b < halfN {
                    bandEnergy += mags[b]
                }
                let meanMag = sqrtf(bandEnergy / Float(range.count)) / Float(n)
                let bandDb = 20.0 * log10f(max(meanMag, 1e-6))
                // Boost upper-frequency bands slightly since speech rolls off ~6 dB/octave
                let tiltBoost: Float = abs(Float(i) - 4.0) * 3.8
                let norm = max(0.0, min(1.0, (bandDb + 54.0 + tiltBoost) / 22.0))
                // Add spectral-flux emphasis so rapid syllable changes make individual bars dance vividly
                let flux = max(0.0, norm - prevBandEnergy[i]) * 0.75
                prevBandEnergy[i] = prevBandEnergy[i] * 0.45 + norm * 0.55
                let combined = min(1.0, powf(norm, 0.65) + flux)
                let punchy = combined * (0.15 + 0.85 * speechGate)
                bandTargets[i] = max(0.03, min(1.0, punchy))
            }
        } else {
            for i in 0..<barCount {
                bandTargets[i] = max(0.03, speechGate)
            }
        }

        // Ultra-snappy attack (0.90) for instant syllable bounce, crisp release (0.58)
        var nextBars = [Float](repeating: 0.03, count: barCount)
        for i in 0..<barCount {
            let prev = barHistory[i]
            let target = bandTargets[i]
            if target > prev {
                nextBars[i] = prev * 0.10 + target * 0.90
            } else {
                nextBars[i] = prev * 0.42 + target * 0.58
            }
        }
        barHistory = nextBars
        onWaveformBars?(nextBars)
    }
}
