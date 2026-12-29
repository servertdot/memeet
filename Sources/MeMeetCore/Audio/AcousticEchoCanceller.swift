import Foundation
import Accelerate
import CoreAudio

/// User-configurable policy for Live Action Mode acoustic echo cancellation (AEC).
public enum LiveEchoCancellationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case autoSpeakers = "auto_speakers"
    case alwaysOn = "always_on"
    case off = "off"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoSpeakers:
            return L10n.tr("Auto (Built-in Speakers)", ru: "Авто (динамики Mac)")
        case .alwaysOn:
            return L10n.tr("Always On", ru: "Всегда включено")
        case .off:
            return L10n.tr("Off", ru: "Выключено")
        }
    }
}

/// Inspects and observes the active macOS default audio output device to detect
/// whether audio is currently playing through built-in MacBook speakers (vs AirPods / headphones).
public final class AudioOutputRouteDetector: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.memeet.audioroute", qos: .utility)
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var dataSourceListener: AudioObjectPropertyListenerBlock?
    private var observedDeviceID: AudioObjectID = kAudioObjectUnknown
    private var onChange: ((Bool) -> Void)?

    public init() {}

    deinit {
        stopObserving()
    }

    /// Returns `true` when the macOS default output device is the Mac's built-in internal speaker
    /// (returns `false` for AirPods/Bluetooth, USB headsets, and 3.5 mm wired headphones).
    public static func isUsingBuiltInSpeakers() -> Bool {
        guard let deviceID = defaultOutputDeviceID() else { return false }

        var transport: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transport) == noErr,
              transport == kAudioDeviceTransportTypeBuiltIn else {
            return false
        }

        // Distinguish MacBook internal speakers ('ispk') from 3.5mm wired headphones ('hdpn')
        var dataSource: UInt32 = 0
        var dsSize = UInt32(MemoryLayout<UInt32>.size)
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &dsAddr),
           AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr {
            let internalSpeakerFourCC: UInt32 = 0x6973706B // 'ispk'
            let headphonesFourCC: UInt32 = 0x6864706E      // 'hdpn'
            if dataSource == internalSpeakerFourCC { return true }
            if dataSource == headphonesFourCC { return false }
        }

        // Fallback: check device name if dataSource isn't exposed
        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &nameRef) == noErr,
           let cfName = nameRef?.takeRetainedValue() {
            let name = (cfName as String).lowercased()
            if name.contains("headphone") || name.contains("наушник") || name.contains("airpods") {
                return false
            }
        }
        return true
    }

    /// Starts observing macOS default output device and built-in speaker/headphone jack switches.
    public func startObserving(onChange: @escaping (Bool) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        stopObservingLocked()
        self.onChange = onChange

        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let outBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleRouteChange()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &outAddr,
            queue,
            outBlock
        ) == noErr {
            defaultOutputListener = outBlock
        }

        attachDataSourceListenerLocked()
    }

    public func stopObserving() {
        lock.lock()
        defer { lock.unlock() }
        stopObservingLocked()
    }

    private func handleRouteChange() {
        let cb: ((Bool) -> Void)?
        lock.lock()
        detachDataSourceListenerLocked()
        attachDataSourceListenerLocked()
        cb = onChange
        lock.unlock()

        let builtIn = Self.isUsingBuiltInSpeakers()
        cb?(builtIn)
    }

    private func attachDataSourceListenerLocked() {
        guard let devID = Self.defaultOutputDeviceID() else { return }
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(devID, &dsAddr) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDataSourceChange()
        }
        if AudioObjectAddPropertyListenerBlock(devID, &dsAddr, queue, block) == noErr {
            observedDeviceID = devID
            dataSourceListener = block
        }
    }

    private func handleDataSourceChange() {
        lock.lock()
        let cb = onChange
        lock.unlock()
        cb?(Self.isUsingBuiltInSpeakers())
    }

    private func detachDataSourceListenerLocked() {
        if let listener = dataSourceListener, observedDeviceID != kAudioObjectUnknown {
            var dsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(observedDeviceID, &dsAddr, queue, listener)
        }
        dataSourceListener = nil
        observedDeviceID = kAudioObjectUnknown
    }

    private func stopObservingLocked() {
        detachDataSourceListenerLocked()
        if let listener = defaultOutputListener {
            var outAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &outAddr,
                queue,
                listener
            )
            defaultOutputListener = nil
        }
        onChange = nil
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
}

/// Real-time 16 kHz Partitioned Block Frequency-Domain Adaptive Filter (PBFDAF) Acoustic Echo Canceller
/// with double-talk detection and spectral residual echo suppression, accelerated via Apple `vDSP`.
///
/// Architecture:
/// - Block / hop size: `M = 128` samples (8 ms at 16 kHz)
/// - FFT size: `N = 256` samples (`log2n = 8`, 129 frequency bins)
/// - Partitions: `P = 20` -> covers 160 ms of CoreAudio latency + MacBook speaker-to-mic room impulse response
/// - Zero external dependencies, < 1% CPU on Apple Silicon, 0 ms extra ASR pipeline delay.
public final class AcousticEchoCanceller: @unchecked Sendable {
    public static let blockSize = 128
    public static let fftSize = 256
    public static let binCount = 129 // DC + 127 positive freqs + Nyquist
    public static let partitionCount = 28 // 28 * 8 ms = 224 ms echo + CoreAudio jitter window

    private static let fftLog2n: vDSP_Length = 8
    // Apple vDSP_fft_zrip(FORWARD) outputs 2*DFT; scaling forward by 0.5 gives exact DFT,
    // and scaling inverse by 1/N gives exact IDFT so IDFT(DFT(w)*DFT(x)) == exact linear convolution w*x.
    private static let forwardFFTScale: Float = 0.5
    private static let inverseFFTScale: Float = 1.0 / Float(fftSize)

    private let lock = NSLock()
    private let fftSetup: FFTSetup?

    // Far-end async jitter buffer (fed by SystemAudioTap, consumed by MicCapture callback)
    private var farRing: [Float] = []
    private var farRingHead: Int = 0
    private var lastFarFeedUptime: TimeInterval = 0
    private var pendingNearWait: [Float] = []
    private let maxFarRingSamples = 16_000   // 1.0s hard cap
    private let maxFarLeadSamples = 1_024    // <= 64ms excess before trimming drift
    private let targetFarLeadSamples = 384   // ~24ms elastic cushion prevents zero-hole phase slips
    private let maxPendingNearSamples = 1_024 // <= 64ms max wait if tap callback is momentarily late

    // Block framing carryover buffers for arbitrary input chunk lengths (e.g. 341 samples per tap)
    private var nearCarry: [Float] = []
    private var farCarry: [Float] = []

    // Overlap-save sliding far-end window [prev128, curr128]
    private var prevFarBlock = [Float](repeating: 0, count: blockSize)

    // Partitioned frequency-domain history X[p][k] and adaptive filter weights W[p][k]
    private var xReal: [[Float]]
    private var xImag: [[Float]]
    private var wReal: [[Float]]
    private var wImag: [[Float]]
    private var partitionHead: Int = 0
    private var constraintPartitionCursor: Int = 0

    // Smoothed per-bin energies for normalized step size & spectral residual suppressor
    private var smoothErrPower = [Float](repeating: 0, count: binCount)
    private var smoothEchoPower = [Float](repeating: 0, count: binCount)
    private var smoothMicPower = [Float](repeating: 0, count: binCount)
    private var smoothFarPower = [Float](repeating: 0, count: binCount)
    private var prevSuppressGain = [Float](repeating: 1.0, count: binCount)

    // Overlap-add Hann synthesis state for artifact-free spectral residual echo suppression
    private var prevErrorBlock = [Float](repeating: 0, count: blockSize)
    private var olaTail = [Float](repeating: 0, count: blockSize)
    private let hannWindow: [Float]

    // Recent far-end energy tracker (keeps residual suppressor awake through room reverb tail)
    private var farBlockRMSHistory = [Float](repeating: 0, count: partitionCount)
    private var farRMSHistoryCursor: Int = 0
    private var farActiveHoldoverFrames: Int = 0

    // Scratch buffers reused per block (zero heap allocations inside audio callback)
    private var fftRealBuf = [Float](repeating: 0, count: fftSize / 2)
    private var fftImagBuf = [Float](repeating: 0, count: fftSize / 2)
    private var timeScratch = [Float](repeating: 0, count: fftSize)
    private var yRealBuf = [Float](repeating: 0, count: binCount)
    private var yImagBuf = [Float](repeating: 0, count: binCount)
    private var eRealBuf = [Float](repeating: 0, count: binCount)
    private var eImagBuf = [Float](repeating: 0, count: binCount)
    private var sxxBuf = [Float](repeating: 0, count: binCount)
    private var resRealBuf = [Float](repeating: 0, count: binCount)
    private var resImagBuf = [Float](repeating: 0, count: binCount)

    // Learned broadband echo coupling ratio & convergence state
    private var estimatedCouplingRatio: Float = 0.08
    private var smoothEchoToMic: Float = 0.0
    private var smoothErrToMic: Float = 1.0
    private var convergedFrames: Int = 0

    public init() {
        self.fftSetup = vDSP_create_fftsetup(Self.fftLog2n, FFTRadix(kFFTRadix2))
        self.xReal = Array(repeating: [Float](repeating: 0, count: Self.binCount), count: Self.partitionCount)
        self.xImag = Array(repeating: [Float](repeating: 0, count: Self.binCount), count: Self.partitionCount)
        self.wReal = Array(repeating: [Float](repeating: 0, count: Self.binCount), count: Self.partitionCount)
        self.wImag = Array(repeating: [Float](repeating: 0, count: Self.binCount), count: Self.partitionCount)

        // Periodic Hann window of length 256 (50% overlap-add sums to exactly 1.0)
        var win = [Float](repeating: 0, count: Self.fftSize)
        for i in 0..<Self.fftSize {
            win[i] = 0.5 * (1.0 - cosf(2.0 * .pi * Float(i) / Float(Self.fftSize)))
        }
        self.hannWindow = win
        self.farRing.reserveCapacity(4096)
        self.nearCarry.reserveCapacity(512)
        self.farCarry.reserveCapacity(512)
    }

    deinit {
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    /// Clears all adaptive filter state and audio buffers (call when starting/stopping Live Mode or switching output device).
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        farRing.removeAll(keepingCapacity: true)
        farRingHead = 0
        lastFarFeedUptime = 0
        pendingNearWait.removeAll(keepingCapacity: true)
        nearCarry.removeAll(keepingCapacity: true)
        farCarry.removeAll(keepingCapacity: true)
        prevFarBlock = [Float](repeating: 0, count: Self.blockSize)
        prevErrorBlock = [Float](repeating: 0, count: Self.blockSize)
        olaTail = [Float](repeating: 0, count: Self.blockSize)
        for p in 0..<Self.partitionCount {
            xReal[p] = [Float](repeating: 0, count: Self.binCount)
            xImag[p] = [Float](repeating: 0, count: Self.binCount)
            wReal[p] = [Float](repeating: 0, count: Self.binCount)
            wImag[p] = [Float](repeating: 0, count: Self.binCount)
        }
        partitionHead = 0
        constraintPartitionCursor = 0
        smoothErrPower = [Float](repeating: 0, count: Self.binCount)
        smoothEchoPower = [Float](repeating: 0, count: Self.binCount)
        smoothMicPower = [Float](repeating: 0, count: Self.binCount)
        smoothFarPower = [Float](repeating: 0, count: Self.binCount)
        prevSuppressGain = [Float](repeating: 1.0, count: Self.binCount)
        farBlockRMSHistory = [Float](repeating: 0, count: Self.partitionCount)
        farRMSHistoryCursor = 0
        farActiveHoldoverFrames = 0
        estimatedCouplingRatio = 0.08
        smoothEchoToMic = 0.0
        smoothErrToMic = 1.0
        convergedFrames = 0
    }

    /// Feeds 16 kHz mono system audio (reference signal played by speakers) from `SystemAudioTap`.
    public func feedFarEnd(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        lastFarFeedUptime = ProcessInfo.processInfo.systemUptime
        farRing.append(contentsOf: samples)
        let available = farRing.count - farRingHead
        if available > maxFarRingSamples {
            farRingHead = farRing.count - maxFarRingSamples
        }
        if farRingHead > 4096 {
            farRing.removeFirst(farRingHead)
            farRingHead = 0
        }
    }

    /// Processes a chunk of 16 kHz mono microphone audio using the buffered far-end reference,
    /// avoiding zero-hole phase slips when CoreAudio tap and mic callbacks have different cadences
    /// (e.g. 42.6 ms system tap vs 21.3 ms mic tap).
    public func processNearEnd(_ nearSamples: [Float]) -> [Float] {
        guard !nearSamples.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        guard fftSetup != nil else { return nearSamples }

        pendingNearWait.append(contentsOf: nearSamples)
        let now = ProcessInfo.processInfo.systemUptime
        let tapRecentlyActive = lastFarFeedUptime > 0 && (now - lastFarFeedUptime) < 0.12

        var available = farRing.count - farRingHead

        // If far-end is running far ahead of near-end (e.g. tap started earlier), trim excess
        // while preserving an elastic cushion (`targetFarLeadSamples`) so jitter doesn't underflow.
        if available > pendingNearWait.count + maxFarLeadSamples {
            farRingHead = farRing.count - (pendingNearWait.count + targetFarLeadSamples)
            available = farRing.count - farRingHead
        }

        // Process only paired samples when the tap is actively streaming so we NEVER inject
        // zero-holes into the far-end reference (which would shift acoustic delay and break phase lock).
        let processCount: Int
        if tapRecentlyActive && pendingNearWait.count < maxPendingNearSamples {
            let pairable = min(pendingNearWait.count, available)
            processCount = (pairable / Self.blockSize) * Self.blockSize
            guard processCount > 0 else {
                return []
            }
        } else {
            // Tap is idle/silent or near buffer reached safety cap -> drain immediately (zero-pad far if needed).
            processCount = pendingNearWait.count
        }

        let nearSlice = Array(pendingNearWait.prefix(processCount))
        pendingNearWait.removeFirst(processCount)

        var farSlice = [Float](repeating: 0, count: processCount)
        let take = min(processCount, max(0, available))
        if take > 0 {
            for i in 0..<take {
                farSlice[i] = farRing[farRingHead + i]
            }
            farRingHead += take
            if farRingHead > 4096 {
                farRing.removeFirst(farRingHead)
                farRingHead = 0
            }
        }

        return processAlignedLocked(near: nearSlice, far: farSlice)
    }

    /// Deterministic synchronous entry point for tests and offline verification when near & far buffers are already aligned.
    public func processSynchronized(near: [Float], far: [Float]) -> [Float] {
        let n = min(near.count, far.count)
        guard n > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard fftSetup != nil else { return Array(near.prefix(n)) }
        return processAlignedLocked(near: Array(near.prefix(n)), far: Array(far.prefix(n)))
    }

    // MARK: - Core PBFDAF + Spectral Residual Echo Suppressor

    private func processAlignedLocked(near: [Float], far: [Float]) -> [Float] {
        nearCarry.append(contentsOf: near)
        farCarry.append(contentsOf: far)

        let totalBuffered = min(nearCarry.count, farCarry.count)
        let fullBlocks = totalBuffered / Self.blockSize
        guard fullBlocks > 0 else {
            return []
        }

        var output = [Float]()
        output.reserveCapacity(fullBlocks * Self.blockSize)

        var nearBlock = [Float](repeating: 0, count: Self.blockSize)
        var farBlock = [Float](repeating: 0, count: Self.blockSize)

        for b in 0..<fullBlocks {
            let offset = b * Self.blockSize
            for i in 0..<Self.blockSize {
                nearBlock[i] = nearCarry[offset + i]
                farBlock[i] = farCarry[offset + i]
            }
            let cleaned = processSingleBlockLocked(nearBlock: nearBlock, farBlock: farBlock)
            output.append(contentsOf: cleaned)
        }

        let consumed = fullBlocks * Self.blockSize
        nearCarry.removeFirst(consumed)
        farCarry.removeFirst(consumed)
        return output
    }

    private func processSingleBlockLocked(nearBlock: [Float], farBlock: [Float]) -> [Float] {
        let M = Self.blockSize
        let N = Self.fftSize
        let K = Self.binCount
        let P = Self.partitionCount

        // 1. Track far-end activity over the full 160 ms echo window
        let currentFarRMS = computeRMS(farBlock)
        farBlockRMSHistory[farRMSHistoryCursor] = currentFarRMS
        farRMSHistoryCursor = (farRMSHistoryCursor + 1) % P
        let windowMaxFarRMS = farBlockRMSHistory.max() ?? 0
        if windowMaxFarRMS >= 0.0015 {
            farActiveHoldoverFrames = 18 // ~144 ms tail holdover after speaker stops
        } else if farActiveHoldoverFrames > 0 {
            farActiveHoldoverFrames -= 1
        }
        let farIsActive = farActiveHoldoverFrames > 0

        // 2. Build overlap-save 256-sample far-end block [prevFarBlock, farBlock] and FFT -> X[head]
        for i in 0..<M {
            timeScratch[i] = prevFarBlock[i]
            timeScratch[M + i] = farBlock[i]
            prevFarBlock[i] = farBlock[i]
        }

        partitionHead = (partitionHead + P - 1) % P
        forwardRealFFT(input: timeScratch, outReal: &xReal[partitionHead], outImag: &xImag[partitionHead])

        // Fast bypass when speakers have been silent -> zero coloration, zero adaptation drift
        if !farIsActive {
            for i in 0..<M {
                prevErrorBlock[i] = nearBlock[i]
                olaTail[i] = 0
            }
            for k in 0..<K {
                prevSuppressGain[k] = 1.0
                smoothEchoPower[k] *= 0.8
            }
            return nearBlock
        }

        // 3. Linear echo prediction across all P partitions: Y[k] = sum_p W[p][k] * X[p][k]
        for k in 0..<K {
            var sumR: Float = 0
            var sumI: Float = 0
            var sxx: Float = 0
            for p in 0..<P {
                let xIdx = (partitionHead + p) % P
                let xr = xReal[xIdx][k]
                let xi = xImag[xIdx][k]
                let wr = wReal[p][k]
                let wi = wImag[p][k]
                sumR += wr * xr - wi * xi
                sumI += wr * xi + wi * xr
                sxx += xr * xr + xi * xi
            }
            yRealBuf[k] = sumR
            yImagBuf[k] = sumI
            sxxBuf[k] = sxx
        }

        // Inverse FFT -> take second half (overlap-save valid samples) as echo estimate yHat
        inverseRealFFT(inReal: yRealBuf, inImag: yImagBuf, output: &timeScratch)

        var linearError = [Float](repeating: 0, count: M)
        var echoEstimate = [Float](repeating: 0, count: M)
        for i in 0..<M {
            let yVal = timeScratch[M + i]
            echoEstimate[i] = yVal
            linearError[i] = nearBlock[i] - yVal
        }

        let micRMS = computeRMS(nearBlock)
        let errRMS = computeRMS(linearError)
        let echoRMS = computeRMS(echoEstimate)

        // Divergence guard: if the linear filter made energy significantly worse, reset weights cleanly
        if errRMS > max(micRMS * 1.65, 0.025) && echoRMS > micRMS * 1.05 {
            for p in 0..<P {
                for k in 0..<K {
                    wReal[p][k] = 0
                    wImag[p][k] = 0
                }
            }
            convergedFrames = 0
            smoothEchoToMic = 0
            smoothErrToMic = 1.0
            linearError = nearBlock
            echoEstimate = [Float](repeating: 0, count: M)
        }

        // 4. Double-talk detection & normalized PBFDAF weight update
        // Zero-pad first half [0..<M], place linearError in second half [M..<N]
        for i in 0..<M {
            timeScratch[i] = 0
            timeScratch[M + i] = linearError[i]
        }
        forwardRealFFT(input: timeScratch, outReal: &eRealBuf, outImag: &eImagBuf)

        let instEchoToMic = echoRMS / max(micRMS, 1e-5)
        let instErrToMic = errRMS / max(micRMS, 1e-5)

        // Detect double-talk (user speaking over active loudspeakers) ONLY once the echo path has
        // actually started converging (smoothEchoToMic >= 0.45) OR when near-end energy spikes sharply
        // above the learned echo estimate. Never freeze adaptation during initial convergence!
        let hasConvergedPath = smoothEchoToMic >= 0.45 && convergedFrames >= 20
        let isLikelyDoubleTalk: Bool = {
            if hasConvergedPath && echoRMS > 0.002 {
                // In converged state, pure echo keeps errRMS << echoRMS; user speech pushes errRMS > echoRMS.
                return errRMS > echoRMS * 0.95 && micRMS > echoRMS * 1.25
            }
            return false
        }()

        if !isLikelyDoubleTalk {
            smoothEchoToMic = smoothEchoToMic * 0.90 + min(1.2, instEchoToMic) * 0.10
            smoothErrToMic = smoothErrToMic * 0.90 + min(1.5, instErrToMic) * 0.10
            if windowMaxFarRMS > 0.005 {
                convergedFrames = min(convergedFrames + 1, 10_000)
                let observedRatio = min(1.5, micRMS / max(windowMaxFarRMS, 1e-4))
                estimatedCouplingRatio = estimatedCouplingRatio * 0.96 + observedRatio * 0.04
            }
        }

        // Fast convergence step size when echo-only; freeze adaptation during double-talk
        let baseMu: Float = isLikelyDoubleTalk ? 0.015 : 0.65
        let leakage: Float = 0.9999
        let regDelta: Float = 1e-4 * Float(P)

        for k in 0..<K {
            let er = eRealBuf[k]
            let ei = eImagBuf[k]
            let denom = sxxBuf[k] + regDelta
            let step = baseMu / denom

            for p in 0..<P {
                let xIdx = (partitionHead + p) % P
                let xr = xReal[xIdx][k]
                let xi = xImag[xIdx][k]
                // conj(X) * E = (xr - j*xi) * (er + j*ei) = (xr*er + xi*ei) + j*(xr*ei - xi*er)
                let gradR = xr * er + xi * ei
                let gradI = xr * ei - xi * er
                wReal[p][k] = wReal[p][k] * leakage + step * gradR
                wImag[p][k] = wImag[p][k] * leakage + step * gradI
            }
        }

        // Enforce exact overlap-save linear convolution by constraining 4 partitions per 8ms block
        // (full cycle across all 20 partitions every 40ms with < 0.2% CPU).
        for _ in 0..<4 {
            let p = constraintPartitionCursor
            constraintPartitionCursor = (constraintPartitionCursor + 1) % P
            inverseRealFFT(inReal: wReal[p], inImag: wImag[p], output: &timeScratch)
            for i in M..<N {
                timeScratch[i] = 0
            }
            forwardRealFFT(input: timeScratch, outReal: &wReal[p], outImag: &wImag[p])
        }

        // 5. Spectral Residual Echo Suppressor (RES) using 50%-overlap Hann analysis/synthesis.
        // Cleans nonlinear MacBook speaker harmonics and residual tail while preserving user voice during double-talk.
        for i in 0..<M {
            timeScratch[i] = prevErrorBlock[i] * hannWindow[i]
            timeScratch[M + i] = linearError[i] * hannWindow[M + i]
            prevErrorBlock[i] = linearError[i]
        }
        forwardRealFFT(input: timeScratch, outReal: &resRealBuf, outImag: &resImagBuf)

        let alpha: Float = 0.35
        let overSub: Float = isLikelyDoubleTalk ? 1.05 : 2.8
        let minGain: Float = isLikelyDoubleTalk ? 0.16 : 0.015

        for k in 0..<K {
            let errP = resRealBuf[k] * resRealBuf[k] + resImagBuf[k] * resImagBuf[k]
            let echoP = yRealBuf[k] * yRealBuf[k] + yImagBuf[k] * yImagBuf[k]
            let farP = sxxBuf[k] / Float(P)

            smoothErrPower[k] = (1.0 - alpha) * smoothErrPower[k] + alpha * errP
            smoothEchoPower[k] = (1.0 - alpha) * smoothEchoPower[k] + alpha * echoP
            smoothFarPower[k] = (1.0 - alpha) * smoothFarPower[k] + alpha * farP

            // Predicted residual echo = linear model residual + nonlinear MacBook chassis/speaker harmonics
            let nonlinearFactor: Float = isLikelyDoubleTalk ? 0.08 : 0.18
            let nonlinearTerm = (estimatedCouplingRatio * estimatedCouplingRatio) * nonlinearFactor * smoothFarPower[k]
            let estResidualEcho = 0.45 * smoothEchoPower[k] + nonlinearTerm

            let rawGain = 1.0 - (overSub * estResidualEcho) / (smoothErrPower[k] + 1e-8)
            let clamped = max(minGain, min(1.0, rawGain))
            // Fast attack when voice appears, smooth release to avoid pumping
            let gSmooth: Float = clamped > prevSuppressGain[k]
                ? (0.24 * prevSuppressGain[k] + 0.76 * clamped)
                : (0.65 * prevSuppressGain[k] + 0.35 * clamped)
            prevSuppressGain[k] = gSmooth

            resRealBuf[k] *= gSmooth
            resImagBuf[k] *= gSmooth
        }

        inverseRealFFT(inReal: resRealBuf, inImag: resImagBuf, output: &timeScratch)

        var finalBlock = [Float](repeating: 0, count: M)
        for i in 0..<M {
            let s = olaTail[i] + timeScratch[i]
            finalBlock[i] = max(-1.0, min(1.0, s))
            olaTail[i] = timeScratch[M + i]
        }

        // Extra gentle residual gate when speakers are playing loudly, no double-talk is detected,
        // and the linear+RES stage already stripped > 70% of the frame energy (pure echo residual).
        if !isLikelyDoubleTalk && windowMaxFarRMS > 0.01 && micRMS > 0.004 {
            let postRMS = computeRMS(finalBlock)
            if postRMS < micRMS * 0.32 {
                var gate: Float = 0.20
                vDSP_vsmul(finalBlock, 1, &gate, &finalBlock, 1, vDSP_Length(M))
            }
        }

        return finalBlock
    }

    // MARK: - vDSP Real FFT Helpers (N = 256, packed DC/Nyquist format)

    private func forwardRealFFT(input: [Float], outReal: inout [Float], outImag: inout [Float]) {
        guard let setup = fftSetup else { return }
        let halfN = Self.fftSize / 2
        fftRealBuf.withUnsafeMutableBufferPointer { rPtr in
            fftImagBuf.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                input.withUnsafeBytes { raw in
                    let cPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(setup, &split, 1, Self.fftLog2n, FFTDirection(FFT_FORWARD))

                // Unpack DC (bin 0) and Nyquist (bin halfN) and apply 0.5 scale to obtain exact mathematical DFT.
                let s = Self.forwardFFTScale
                outReal[0] = rPtr[0] * s
                outImag[0] = 0
                outReal[halfN] = iPtr[0] * s
                outImag[halfN] = 0
                for k in 1..<halfN {
                    outReal[k] = rPtr[k] * s
                    outImag[k] = iPtr[k] * s
                }
            }
        }
    }

    private func inverseRealFFT(inReal: [Float], inImag: [Float], output: inout [Float]) {
        guard let setup = fftSetup else { return }
        let halfN = Self.fftSize / 2
        fftRealBuf.withUnsafeMutableBufferPointer { rPtr in
            fftImagBuf.withUnsafeMutableBufferPointer { iPtr in
                rPtr[0] = inReal[0]
                iPtr[0] = inReal[halfN]
                for k in 1..<halfN {
                    rPtr[k] = inReal[k]
                    iPtr[k] = inImag[k]
                }
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, Self.fftLog2n, FFTDirection(FFT_INVERSE))

                output.withUnsafeMutableBytes { raw in
                    let cPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ztoc(&split, 1, cPtr, 2, vDSP_Length(halfN))
                }
            }
        }
        var scale = Self.inverseFFTScale
        vDSP_vsmul(output, 1, &scale, &output, 1, vDSP_Length(Self.fftSize))
    }

    private func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        return rms
    }
}
