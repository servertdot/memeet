import Foundation
import AVFoundation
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

public final class MicCapture: @unchecked Sendable {
    public static let targetSampleRate: Double = 16_000

    private let engine = AVAudioEngine()
    private var isRunning = false
    private let lock = NSLock()
    private var barHistory: [Float] = Array(repeating: 0.08, count: 9)

    public var onAudioChunk: (([Float]) -> Void)?
    public var onWaveformBars: (([Float]) -> Void)?

    public init() {}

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
        lock.lock()
        defer { lock.unlock() }
        if isRunning { return }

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
            guard let self else { return }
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
        isRunning = true
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine.reset()
        isRunning = false
        barHistory = Array(repeating: 0.08, count: 9)
    }

    private func emitWaveform(samples: [Float]) {
        guard !samples.isEmpty else { return }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        // Map voice RMS (~0.004 .. 0.18) smoothly onto [0.12, 1.0]
        let db = 20.0 * log10f(max(rms, 1e-5))
        let normalized = max(0.0, min(1.0, (db + 52.0) / 38.0))
        let shaped = powf(normalized, 0.85)

        // Compute 9 symmetric-feeling dynamic bars from sub-windows of this chunk + smooth history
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
            // Center bars slightly taller like a classic voice pill equalizer
            let centerDist = abs(Float(i) - Float(barCount - 1) / 2.0) / (Float(barCount - 1) / 2.0)
            let envelope = 1.0 - 0.35 * centerDist
            let target = max(0.14, min(1.0, (0.45 * shaped + 0.55 * subNorm) * envelope))
            nextBars[i] = barHistory[i] * 0.42 + target * 0.58
        }
        barHistory = nextBars
        onWaveformBars?(nextBars)
    }
}
