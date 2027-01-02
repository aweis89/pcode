import AVFoundation
import SwiftUI
import Testing
@testable import PcodeMobile

@MainActor
struct VoiceDraftTests {
    private final class Recorder: SpeechTranscribing {
        let events: SpeechEvents
        var final = ""
        var onFinish: () -> Void = {}

        init(_ events: SpeechEvents) { self.events = events }
        func start() async throws { events.listening(true) }
        func finish() async -> String {
            onFinish()
            return final
        }
        func cancel() async {}
    }

    @Test func onlyFinalWordsAreCommitted() async {
        let voice = VoiceDraft()
        await voice.record { events in
            let recorder = Recorder(events)
            events.text("hello", " there")
            recorder.final = " Hello world. "
            return recorder
        }
        var draft = "Keep this\n"
        #expect(voice.preview(draft) == "Keep this\nhello there")
        await voice.finish(cleanup: false) { complete in
            #expect(complete)
            draft = voice.preview(draft)
        }
        #expect(draft == "Keep this\nHello world.")
        #expect(!voice.active)
        #expect(voice.heard.isEmpty)
    }

    @Test func interruptionInvalidatesLateResults() async {
        let voice = VoiceDraft()
        var previous: SpeechEvents?
        await voice.record { events in
            previous = events
            let recorder = Recorder(events)
            recorder.final = "stale"
            recorder.onFinish = { events.interrupted(.microphoneChanged) }
            return recorder
        }
        await voice.finish(cleanup: false) { _ in Issue.record("Sent interrupted dictation") }
        #expect(voice.problem != nil)
        await voice.record { Recorder($0) }
        previous?.text("late", "words")
        previous?.interrupted(.microphoneChanged)
        #expect(voice.listening)
        #expect(voice.preview("original") == "original")
        voice.cancel()
    }

    @Test func interruptSavesPreviewOnceEvenDuringFinish() async {
        let voice = VoiceDraft()
        var text = "Original"
        let draft = Binding(get: { text }, set: { text = $0 })
        await voice.record(draft: draft) { events in
            events.text("first", " second")
            let recorder = Recorder(events)
            recorder.onFinish = { events.interrupted(.microphoneChanged) }
            recorder.final = "late"
            return recorder
        }
        #expect(UIApplication.shared.isIdleTimerDisabled)
        await voice.finish(cleanup: false) { _ in Issue.record("Sent interrupted speech") }
        voice.interrupt()
        #expect(text == "Original first second")
        #expect(!voice.active)
        await voice.record(draft: draft) { events in
            events.text("", "discard")
            return Recorder(events)
        }
        voice.cancel()
        voice.interrupt()
        #expect(text == "Original first second")
    }

    @Test func staysAwakeBeforeListening() async {
        let voice = VoiceDraft()
        await voice.record { events in
            #expect(UIApplication.shared.isIdleTimerDisabled)
            #expect(!voice.listening)
            return Recorder(events)
        }
        voice.cancel()
    }

    @Test func partialWordsNeedReview() async {
        let voice = VoiceDraft()
        await voice.record { events in
            events.text("", "partial")
            return Recorder(events)
        }
        var draft = "original"
        await voice.finish(cleanup: false) { complete in
            #expect(!complete)
            draft = voice.preview(draft)
        }
        #expect(draft == "original partial")
        #expect(voice.problem != nil)
    }

    @Test func cancellingDuringFinishPreventsSubmission() async {
        let voice = VoiceDraft()
        await voice.record { events in
            let recorder = Recorder(events)
            recorder.final = "discard me"
            recorder.onFinish = voice.cancel
            return recorder
        }
        await voice.finish(cleanup: false) { _ in Issue.record("Sent after Cancel") }
        #expect(!voice.active)
        #expect(voice.problem == nil)
    }

    @Test func silenceDoesNotSendAnExistingDraft() async {
        let voice = VoiceDraft()
        await voice.record { Recorder($0) }
        await voice.finish(cleanup: false) { _ in Issue.record("Sent without speech") }
        #expect(!voice.active)
        #expect(voice.problem != nil)
    }

    /// The engine reuses its buffer, and only the first channel has the voice.
    @Test func microphoneAudioIsACopyOfTheVoice() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let mono = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        buffer.frameLength = 32
        for channel in 0..<2 { for i in 0..<32 { buffer.floatChannelData![channel][i] = Float(i + channel * 100) } }
        let voice = try #require(Microphone.copy(buffer, as: mono))
        buffer.floatChannelData![0][31] = 0
        #expect(voice.frameLength == 32)
        #expect(voice.format.channelCount == 1)
        #expect(voice.floatChannelData![0][31] == 31)
    }
}
