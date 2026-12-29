import Foundation
import Testing
@testable import MeMeetCore

@Suite("MeetingRecorder Per-Channel Mute")
struct MeetingRecorderMuteTests {

    @Test("Independent mic and system audio mute gates and clears callbacks")
    func independentMicAndSystemAudioMute() {
        let recorder = MeetingRecorder()
        let lock = NSLock()
        var clearedPartials: [MeetingChannel] = []
        var zeroedLevels: [MeetingChannel] = []

        recorder.onPartialText = { channel, text in
            guard text.isEmpty else { return }
            lock.lock()
            clearedPartials.append(channel)
            lock.unlock()
        }
        recorder.onAudioLevel = { channel, level in
            guard level == 0 else { return }
            lock.lock()
            zeroedLevels.append(channel)
            lock.unlock()
        }

        #expect(!recorder.isMicMuted)
        #expect(!recorder.isSystemAudioMuted)
        #expect(recorder.shouldCapture(channel: .me))
        #expect(recorder.shouldCapture(channel: .remote))

        // Mute mic only
        recorder.setMicMuted(true)
        #expect(recorder.isMicMuted)
        #expect(!recorder.isSystemAudioMuted)
        #expect(!recorder.shouldCapture(channel: .me))
        #expect(recorder.shouldCapture(channel: .remote))

        // Mute system audio too
        recorder.setSystemAudioMuted(true)
        #expect(recorder.isMicMuted)
        #expect(recorder.isSystemAudioMuted)
        #expect(!recorder.shouldCapture(channel: .me))
        #expect(!recorder.shouldCapture(channel: .remote))

        // Unmute mic independently while system audio remains muted
        recorder.setMicMuted(false)
        #expect(!recorder.isMicMuted)
        #expect(recorder.isSystemAudioMuted)
        #expect(recorder.shouldCapture(channel: .me))
        #expect(!recorder.shouldCapture(channel: .remote))

        lock.lock()
        let partialsSnapshot = clearedPartials
        let levelsSnapshot = zeroedLevels
        lock.unlock()
        #expect(partialsSnapshot.contains(.me))
        #expect(partialsSnapshot.contains(.remote))
        #expect(levelsSnapshot.contains(.me))
        #expect(levelsSnapshot.contains(.remote))

        // Stop resets mute flags cleanly
        recorder.stop(discardPending: true)
        #expect(!recorder.isMicMuted)
        #expect(!recorder.isSystemAudioMuted)
        #expect(recorder.shouldCapture(channel: .me))
        #expect(recorder.shouldCapture(channel: .remote))
    }

    @Test("Repeated mute calls are idempotent and stop clears state")
    func idempotentMuteTransitions() {
        let recorder = MeetingRecorder()
        let lock = NSLock()
        var micClearCount = 0

        recorder.onPartialText = { channel, text in
            guard channel == .me, text.isEmpty else { return }
            lock.lock()
            micClearCount += 1
            lock.unlock()
        }

        recorder.setMicMuted(true)
        recorder.setMicMuted(true)
        #expect(recorder.isMicMuted)

        lock.lock()
        let countAfterDoubleMute = micClearCount
        lock.unlock()
        // Immediate callback + async queue callback at most once for the single true transition
        #expect(countAfterDoubleMute >= 1)
        #expect(countAfterDoubleMute <= 2)

        recorder.setMicMuted(false)
        #expect(!recorder.isMicMuted)
        #expect(recorder.shouldCapture(channel: .me))
    }
}
