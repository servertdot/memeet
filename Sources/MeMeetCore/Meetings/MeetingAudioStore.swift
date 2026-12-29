import Foundation
@preconcurrency import AVFoundation
import Accelerate

public enum MeetingAudioStoreError: LocalizedError {
    case formatCreationFailed
    case converterCreationFailed
    case bufferAllocationFailed
    case conversionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .formatCreationFailed:
            return L10n.tr(
                "Failed to create 16 kHz mono audio format.",
                ru: "Не удалось создать аудиоформат 16 kHz mono."
            )
        case .converterCreationFailed:
            return L10n.tr(
                "Failed to create audio format converter.",
                ru: "Не удалось создать конвертер аудиоформата."
            )
        case .bufferAllocationFailed:
            return L10n.tr(
                "Failed to allocate audio conversion buffer.",
                ru: "Не удалось выделить буфер для конвертации аудио."
            )
        case .conversionFailed(let detail):
            return L10n.tr(
                "Failed to decode meeting audio: \(detail)",
                ru: "Не удалось декодировать аудио встречи: \(detail)"
            )
        }
    }
}

public enum MeetingAudioStore {
    public static let targetSampleRate: Double = 16_000

    /// Default directory for persisted meeting `.m4a` audio recordings:
    /// `~/Library/Application Support/MeMeet/audio` (created automatically if missing).
    public static var defaultAudioDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base
            .appendingPathComponent("MeMeet", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func audioURL(forMeetingId id: Int64, directory: URL = defaultAudioDirectory) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("meeting_\(id).m4a")
    }

    /// Decodes any AVAudioFile-readable audio file (`.m4a`, `.wav`, `.mp3`, etc.) into 16 kHz mono Float32 PCM samples.
    public static func decodeAudioFileTo16kMono(url: URL) throws -> [Float] {
        let audioFile = try AVAudioFile(forReading: url)
        let sourceFormat = audioFile.processingFormat

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw MeetingAudioStoreError.formatCreationFailed
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw MeetingAudioStoreError.converterCreationFailed
        }

        let readChunkFrames: AVAudioFrameCount = 8_192
        let outChunkFrames: AVAudioFrameCount = 8_192

        guard let readBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: readChunkFrames),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outChunkFrames) else {
            throw MeetingAudioStoreError.bufferAllocationFailed
        }

        let estimatedCount = Int(Double(max(0, audioFile.length)) * (targetSampleRate / max(1.0, sourceFormat.sampleRate))) + 1_024
        var samples: [Float] = []
        samples.reserveCapacity(max(0, estimatedCount))

        var reachedEOF = false
        var readFailure: Error?

        while true {
            outBuffer.frameLength = 0
            var convError: NSError?

            let status = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
                if reachedEOF || audioFile.framePosition >= audioFile.length {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                readBuffer.frameLength = 0
                let remaining = audioFile.length - audioFile.framePosition
                let framesToRead = AVAudioFrameCount(min(Int64(readChunkFrames), remaining))
                guard framesToRead > 0 else {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                do {
                    try audioFile.read(into: readBuffer, frameCount: framesToRead)
                } catch {
                    readFailure = error
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                if readBuffer.frameLength == 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                outStatus.pointee = .haveData
                return readBuffer
            }

            if let channelData = outBuffer.floatChannelData?[0], outBuffer.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: channelData, count: Int(outBuffer.frameLength)))
            }

            if let readFailure {
                throw readFailure
            }
            if status == .error {
                throw MeetingAudioStoreError.conversionFailed(convError?.localizedDescription ?? "Unknown conversion error")
            }
            if status == .endOfStream {
                break
            }
            if reachedEOF && (status == .inputRanDry || outBuffer.frameLength == 0) {
                break
            }
        }

        return samples
    }
}

/// Real-time dual-channel AAC `.m4a` writer that mixes `me` (microphone) and `remote` (system audio)
/// streams onto a single wall-clock aligned mono timeline without double-speeding the output.
public final class MeetingAudioWriter: @unchecked Sendable {
    public let outputURL: URL

    private let sampleRate: Double
    private let queue = DispatchQueue(label: "com.memeet.meeting.audiowriter", qos: .utility)

    private var audioFile: AVAudioFile?
    private let pcmFormat: AVAudioFormat
    private var mePending: [Float] = []
    private var remotePending: [Float] = []
    private var lastMeArrival: TimeInterval?
    private var lastRemoteArrival: TimeInterval?
    private let startUptime: TimeInterval
    private let maxLeadSamples: Int
    private let hardCapSamples: Int
    private var isFinished = false
    private var finalizedURL: URL?

    public init(outputURL: URL, sampleRate: Double = 16_000) throws {
        self.outputURL = outputURL
        self.sampleRate = sampleRate
        self.startUptime = ProcessInfo.processInfo.systemUptime
        self.maxLeadSamples = max(1_600, Int(sampleRate * 0.30)) // 0.30 s alignment window
        self.hardCapSamples = max(16_000, Int(sampleRate * 5.0)) // 5.0 s upper cap for single-channel bursts

        let parentDir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw MeetingAudioStoreError.formatCreationFailed
        }
        self.pcmFormat = format

        // AAC-LC mono in `.m4a` container; fall back to 48 kbps if a given sample rate caps bitrate below 64 kbps.
        let primarySettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000
        ]

        if let file = try? AVAudioFile(
            forWriting: outputURL,
            settings: primarySettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        ) {
            self.audioFile = file
        } else {
            let fallbackSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48_000
            ]
            self.audioFile = try AVAudioFile(
                forWriting: outputURL,
                settings: fallbackSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        }
    }

    deinit {
        _ = finish()
    }

    public func append(channel: MeetingChannel, samples: [Float]) {
        guard !samples.isEmpty else { return }
        let arrivalTime = ProcessInfo.processInfo.systemUptime
        queue.async { [weak self] in
            guard let self, !self.isFinished else { return }
            switch channel {
            case .me:
                self.mePending.append(contentsOf: samples)
                self.lastMeArrival = arrivalTime
            case .remote:
                self.remotePending.append(contentsOf: samples)
                self.lastRemoteArrival = arrivalTime
            }
            self.flushAlignedLocked(now: arrivalTime)
        }
    }

    @discardableResult
    public func finish() -> URL? {
        queue.sync {
            if isFinished {
                return finalizedURL
            }
            isFinished = true

            // 1. Flush overlapping region of both channels
            let overlap = min(mePending.count, remotePending.count)
            if overlap > 0 {
                writeMixedLocked(meSlice: mePending.prefix(overlap), remoteSlice: remotePending.prefix(overlap))
                mePending.removeFirst(overlap)
                remotePending.removeFirst(overlap)
            }

            // 2. Flush remaining tail from whichever channel ran slightly longer (padded with silence on the other)
            if !mePending.isEmpty {
                writeSingleLocked(mePending)
                mePending.removeAll(keepingCapacity: false)
            } else if !remotePending.isEmpty {
                writeSingleLocked(remotePending)
                remotePending.removeAll(keepingCapacity: false)
            }

            // 3. Close AVAudioFile so the `.m4a` container header/trailer is finalized on disk
            audioFile = nil

            if let attrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path),
               let fileSize = attrs[.size] as? NSNumber,
               fileSize.int64Value > 0 {
                finalizedURL = outputURL
            } else {
                finalizedURL = nil
            }
            return finalizedURL
        }
    }

    // MARK: - Private Mixing & I/O (queue-isolated)

    private func flushAlignedLocked(now: TimeInterval) {
        // 1. Always mix and flush any overlapped portion present in both buffers
        let overlap = min(mePending.count, remotePending.count)
        if overlap > 0 {
            writeMixedLocked(meSlice: mePending.prefix(overlap), remoteSlice: remotePending.prefix(overlap))
            mePending.removeFirst(overlap)
            remotePending.removeFirst(overlap)
        }

        // 2. If one channel is idle/muted for > 0.3s (or exceeds safety cap), flush the active channel
        //    mixed with silence so the `.m4a` timeline tracks real wall-clock duration without unbounded buffering.
        let idleThresholdSec: TimeInterval = 0.30

        if remotePending.isEmpty && mePending.count > maxLeadSamples {
            let remoteIdleSec = now - (lastRemoteArrival ?? startUptime)
            if remoteIdleSec >= idleThresholdSec || mePending.count > hardCapSamples {
                let flushCount = mePending.count - maxLeadSamples
                writeSingleLocked(mePending.prefix(flushCount))
                mePending.removeFirst(flushCount)
            }
        } else if mePending.isEmpty && remotePending.count > maxLeadSamples {
            let meIdleSec = now - (lastMeArrival ?? startUptime)
            if meIdleSec >= idleThresholdSec || remotePending.count > hardCapSamples {
                let flushCount = remotePending.count - maxLeadSamples
                writeSingleLocked(remotePending.prefix(flushCount))
                remotePending.removeFirst(flushCount)
            }
        }
    }

    private func writeMixedLocked(meSlice: ArraySlice<Float>, remoteSlice: ArraySlice<Float>) {
        let count = min(meSlice.count, remoteSlice.count)
        guard count > 0 else { return }

        var mixed = [Float](repeating: 0, count: count)
        let meStart = meSlice.startIndex
        let remStart = remoteSlice.startIndex
        for i in 0..<count {
            mixed[i] = meSlice[meStart + i] + remoteSlice[remStart + i]
        }

        var lo: Float = -0.98
        var hi: Float = 0.98
        vDSP_vclip(mixed, 1, &lo, &hi, &mixed, 1, vDSP_Length(count))
        writeSamplesLocked(mixed)
    }

    private func writeSingleLocked<C: Collection>(_ samples: C) where C.Element == Float {
        guard !samples.isEmpty else { return }
        var clipped = Array(samples)
        var lo: Float = -0.98
        var hi: Float = 0.98
        vDSP_vclip(clipped, 1, &lo, &hi, &clipped, 1, vDSP_Length(clipped.count))
        writeSamplesLocked(clipped)
    }

    private func writeSamplesLocked(_ samples: [Float]) {
        guard let audioFile, !samples.isEmpty else { return }
        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount
        guard let dst = buffer.floatChannelData?[0] else { return }

        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                dst.update(from: base, count: samples.count)
            }
        }

        try? audioFile.write(from: buffer)
    }
}
