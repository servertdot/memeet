import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import CoreAudio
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
                "Failed to initialize microphone input device.",
                ru: "Не удалось инициализировать микрофон."
            )
        case .converterCreationFailed:
            return L10n.tr(
                "Failed to initialize audio capture output.",
                ru: "Не удалось инициализировать захват аудио."
            )
        }
    }
}

/// Captures microphone audio as 16 kHz mono Float32 using native `AVCaptureSession` +
/// `AVCaptureAudioDataOutput`.
///
/// Compared to `AVAudioEngine`, `AVCaptureSession`:
/// - Negotiates Bluetooth HFP/SCO (AirPods Pro 2) cleanly in ~250–400 ms without
///   `AVAudioEngineConfigurationChange` tap invalidation or A2DP <-> HFP ping-pong loops.
/// - Resamples natively to 16 kHz mono Float32 (~20 ms / 50 FPS chunks) across 48 / 24 / 16 kHz devices.
/// - Hot-swaps seamlessly when the macOS default input device changes mid-recording.
public final class MicCapture: @unchecked Sendable {
    public static let targetSampleRate: Double = 16_000

    private let controlQueue = DispatchQueue(label: "com.memeet.mic.control", qos: .userInteractive)
    private let sampleQueue = DispatchQueue(label: "com.memeet.mic.samples", qos: .userInteractive)

    private var captureSession: AVCaptureSession?
    private var captureInput: AVCaptureDeviceInput?
    private var captureOutput: AVCaptureAudioDataOutput?
    private var delegateProxy: SampleBufferDelegateProxy?
    private var activeDeviceUID: String?
    private var shouldBeRunning = false
    private var startGeneration: UInt64 = 0

    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var pendingRouteSwapWorkItem: DispatchWorkItem?

    private var barHistory: [Float] = Array(repeating: 0.04, count: 9)
    private var prevBandEnergy: [Float] = Array(repeating: 0.0, count: 9)
    private let fftLog2n: vDSP_Length = 8 // 256-point FFT @ 16 kHz -> 62.5 Hz per bin
    private var fftSetup: FFTSetup?

    private let preprocessorLock = NSLock()
    private var _audioPreprocessor: (([Float]) -> [Float])?

    private let deviceLock = NSLock()
    private var _preferredDeviceUID: String?

    private let firstBufferLock = NSLock()
    private var hasEmittedFirstBufferForSession = false

    /// Optional preferred CoreAudio/AVCapture input device UID (nil = system default).
    /// Falls back gracefully to the system default microphone if unavailable or unplugged.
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
    /// Fired once per `start()`/`startAsync()` session at the exact moment the first real
    /// non-empty audio buffer arrives from the capture pipeline (e.g. once AirPods HFP is live).
    public var onFirstAudioBuffer: (() -> Void)?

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
            if shouldBeRunning, let session = captureSession, session.isRunning { return }
            startGeneration &+= 1
            resetFirstBufferFlag()
            shouldBeRunning = true
            installRouteChangeObserversLocked()
            do {
                try startSessionLocked()
            } catch {
                shouldBeRunning = false
                removeRouteChangeObserversLocked()
                throw error
            }
        }
    }

    /// Starts microphone capture asynchronously off the calling thread so Bluetooth HFP/SCO
    /// negotiation never blocks the main UI thread. Safe against `stop()` arriving mid-start.
    public func startAsync(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        resetFirstBufferFlag()
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.startGeneration &+= 1
            let myGen = self.startGeneration
            if self.shouldBeRunning, let session = self.captureSession, session.isRunning {
                completion(.success(()))
                return
            }
            self.resetFirstBufferFlag()
            self.shouldBeRunning = true
            self.installRouteChangeObserversLocked()
            do {
                try self.startSessionLocked()
                guard self.shouldBeRunning, self.startGeneration == myGen else {
                    self.removeRouteChangeObserversLocked()
                    self.teardownSessionLocked()
                    return
                }
                completion(.success(()))
            } catch {
                if self.startGeneration == myGen {
                    self.shouldBeRunning = false
                    self.removeRouteChangeObserversLocked()
                }
                completion(.failure(error))
            }
        }
    }

    public func stop() {
        controlQueue.sync {
            startGeneration &+= 1
            shouldBeRunning = false
            pendingRouteSwapWorkItem?.cancel()
            pendingRouteSwapWorkItem = nil
            removeRouteChangeObserversLocked()
            teardownSessionLocked()
            resetFirstBufferFlag()
            activeDeviceUID = nil
            barHistory = Array(repeating: 0.08, count: 9)
        }
    }

    // MARK: - AVCaptureSession Lifecycle

    private func resolveCaptureDeviceLocked() -> AVCaptureDevice? {
        if let uid = preferredDeviceUID, !uid.isEmpty,
           let preferred = AVCaptureDevice(uniqueID: uid),
           preferred.hasMediaType(.audio) {
            return preferred
        }
        return AVCaptureDevice.default(for: .audio)
    }

    private func startSessionLocked() throws {
        teardownSessionLocked()

        guard let device = resolveCaptureDeviceLocked() else {
            throw MicCaptureError.formatCreationFailed
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            // Fallback to system default if explicit preferred device failed to open
            if preferredDeviceUID != nil,
               let fallback = AVCaptureDevice.default(for: .audio),
               fallback.uniqueID != device.uniqueID,
               let fallbackInput = try? AVCaptureDeviceInput(device: fallback) {
                input = fallbackInput
            } else {
                throw MicCaptureError.formatCreationFailed
            }
        }

        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let proxy = SampleBufferDelegateProxy { [weak self] sampleBuffer in
            self?.handleSampleBuffer(sampleBuffer)
        }
        output.setSampleBufferDelegate(proxy, queue: sampleQueue)

        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw MicCaptureError.formatCreationFailed
        }
        session.addInput(input)

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw MicCaptureError.converterCreationFailed
        }
        session.addOutput(output)
        session.commitConfiguration()

        self.captureSession = session
        self.captureInput = input
        self.captureOutput = output
        self.delegateProxy = proxy
        self.activeDeviceUID = input.device.uniqueID

        session.startRunning()
        guard session.isRunning else {
            teardownSessionLocked()
            throw MicCaptureError.formatCreationFailed
        }
    }

    private func teardownSessionLocked() {
        if let output = captureOutput {
            output.setSampleBufferDelegate(nil, queue: nil)
        }
        if let session = captureSession {
            if session.isRunning {
                session.stopRunning()
            }
            session.beginConfiguration()
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
            session.commitConfiguration()
        }
        captureSession = nil
        captureInput = nil
        captureOutput = nil
        delegateProxy = nil
    }

    private func handleSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let rawSamples = Self.extractFloat32MonoSamples(from: sampleBuffer),
              !rawSamples.isEmpty else {
            return
        }

        let samples: [Float]
        if let processor = self.audioPreprocessor {
            samples = processor(rawSamples)
            guard !samples.isEmpty else { return }
        } else {
            samples = rawSamples
        }

        notifyFirstBufferIfNeeded()
        emitWaveform(samples: samples)
        onAudioChunk?(samples)
    }

    private static func extractFloat32MonoSamples(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        let stride = MemoryLayout<Float>.size
        guard totalLength >= stride else { return nil }

        let count = totalLength / stride
        if CMBlockBufferIsRangeContiguous(blockBuffer, atOffset: 0, length: totalLength) {
            var lengthAtOffset = 0
            var totalLen = 0
            var rawPtr: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLen,
                dataPointerOut: &rawPtr
            )
            if status == kCMBlockBufferNoErr, let ptr = rawPtr {
                return ptr.withMemoryRebound(to: Float.self, capacity: count) { floatPtr in
                    Array(UnsafeBufferPointer(start: floatPtr, count: count))
                }
            }
        }

        var output = [Float](repeating: 0, count: count)
        let copyStatus = output.withUnsafeMutableBytes { dest in
            CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: count * stride,
                destination: dest.baseAddress!
            )
        }
        return copyStatus == kCMBlockBufferNoErr ? output : nil
    }

    // MARK: - First-Buffer Signaling & Hot-Swap Route Changes

    private func resetFirstBufferFlag() {
        firstBufferLock.withLock {
            hasEmittedFirstBufferForSession = false
        }
    }

    private func notifyFirstBufferIfNeeded() {
        let shouldFire = firstBufferLock.withLock { () -> Bool in
            if hasEmittedFirstBufferForSession { return false }
            hasEmittedFirstBufferForSession = true
            return true
        }
        if shouldFire {
            onFirstAudioBuffer?()
        }
    }

    private func installRouteChangeObserversLocked() {
        guard defaultInputListener == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.shouldBeRunning else { return }
            // Ignore system default changes when user explicitly pinned a connected mic
            if let uid = self.preferredDeviceUID, !uid.isEmpty,
               AVCaptureDevice(uniqueID: uid) != nil {
                return
            }
            let newDefaultUID = AudioDeviceManager.defaultInputDeviceUID()
            guard let newDefaultUID, !newDefaultUID.isEmpty, newDefaultUID != self.activeDeviceUID else {
                return
            }
            self.scheduleHotSwapLocked(toDeviceUID: newDefaultUID)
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

    private func scheduleHotSwapLocked(toDeviceUID targetUID: String) {
        pendingRouteSwapWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.shouldBeRunning, let session = self.captureSession else { return }
            guard targetUID != self.activeDeviceUID else { return }
            guard let newDevice = AVCaptureDevice(uniqueID: targetUID),
                  let newInput = try? AVCaptureDeviceInput(device: newDevice) else {
                return
            }
            session.beginConfiguration()
            if let oldInput = self.captureInput {
                session.removeInput(oldInput)
            }
            if session.canAddInput(newInput) {
                session.addInput(newInput)
                self.captureInput = newInput
                self.activeDeviceUID = newDevice.uniqueID
            } else if let oldInput = self.captureInput, session.canAddInput(oldInput) {
                session.addInput(oldInput)
            }
            session.commitConfiguration()
            if !session.isRunning {
                session.startRunning()
            }
        }
        pendingRouteSwapWorkItem = item
        controlQueue.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    // MARK: - 9-Band Real-Time FFT Waveform

    private func emitWaveform(samples: [Float]) {
        guard !samples.isEmpty else { return }
        let barCount = 9

        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        let overallDb = 20.0 * log10f(max(rms, 1e-6))
        let speechGate = max(0.0, min(1.0, (overallDb + 48.0) / 26.0))

        let n = 256
        let halfN = n / 2
        var bandTargets = [Float](repeating: 0.0, count: barCount)

        if let setup = fftSetup, samples.count >= 64 {
            var windowed = [Float](repeating: 0, count: n)
            let copyCount = min(n, samples.count)
            let startOffset = samples.count - copyCount
            for i in 0..<copyCount {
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
                let tiltBoost: Float = abs(Float(i) - 4.0) * 3.8
                let norm = max(0.0, min(1.0, (bandDb + 54.0 + tiltBoost) / 22.0))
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

        for i in 0..<barCount {
            let target = bandTargets[i]
            let prev = barHistory[i]
            let alpha: Float = target > prev ? 0.90 : 0.58
            barHistory[i] = prev + (target - prev) * alpha
        }

        onWaveformBars?(barHistory)
    }
}

private final class SampleBufferDelegateProxy: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let handler: (CMSampleBuffer) -> Void

    init(handler: @escaping (CMSampleBuffer) -> Void) {
        self.handler = handler
        super.init()
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        handler(sampleBuffer)
    }
}
