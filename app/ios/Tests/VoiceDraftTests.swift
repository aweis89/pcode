import AVFoundation
import SwiftUI
import Testing
@testable import PcodeMobile

@MainActor
struct VoiceDraftTests {
    private final class Recorder: SpeechTranscribing {
        let events: SpeechEvents
        var final = ""
        var failure: Error?
        var writesFinishedText = false
        var onFinish: () -> Void = {}

        init(_ events: SpeechEvents) { self.events = events }
        func start() async throws { events.listening(true) }
        func finish() async throws -> String {
            onFinish()
            if let failure { throw failure }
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

    /// A provider like AssemblyAI has the recording, so the text still comes when something
    /// ends the dictation early, with no live text to show for it.
    @Test(arguments: [nil, SpeechInterruption.tooLong]) func interruptionLandsFinishedText(reason: SpeechInterruption?) async {
        let voice = VoiceDraft()
        var text = "Original"
        let draft = Binding { text } set: { text = $0 }
        await voice.record(draft: draft) { events in
            let recorder = Recorder(events)
            recorder.writesFinishedText = true
            recorder.final = "Open Gosti."
            return recorder
        }
        voice.interrupt(reason)
        for _ in 0..<500 where voice.active { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(text == "Original Open Gosti.")
        #expect(voice.problem?.contains(reason == .tooLong ? "longest length" : "interrupted") == true)
    }

    /// Sent, then the phone was locked before the text came back.
    @Test func interruptedWhileFinishingIsNotSent() async {
        let voice = VoiceDraft()
        var text = ""
        await voice.record(draft: Binding { text } set: { text = $0 }) { events in
            let recorder = Recorder(events)
            recorder.writesFinishedText = true
            recorder.final = "Ship it."
            recorder.onFinish = { voice.interrupt() }
            return recorder
        }
        await voice.finish(cleanup: true) { complete in
            #expect(!complete)
            text = voice.preview(text)
        }
        #expect(text == "Ship it.")
        #expect(voice.problem != nil)
    }

    /// Going back to the session list: an interrupted dictation still lands, another is dropped.
    @Test(arguments: [true, false]) func leavingTheScreen(interrupted: Bool) async {
        let voice = VoiceDraft()
        var text = ""
        await voice.record(draft: Binding { text } set: { text = $0 }) { events in
            let recorder = Recorder(events)
            recorder.writesFinishedText = true
            recorder.final = "Ship it."
            return recorder
        }
        if interrupted { voice.interrupt(.tooLong) }
        voice.leave()
        #expect(voice.active == interrupted)
        for _ in 0..<500 where voice.active { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(text == (interrupted ? "Ship it." : ""))
    }

    @Test func finishedTextIsNotCleanedUpAgain() async {
        let voice = VoiceDraft()
        await voice.record { events in
            let recorder = Recorder(events)
            recorder.writesFinishedText = true
            recorder.final = "Open Gosti."
            return recorder
        }
        var draft = ""
        await voice.finish(cleanup: true) { complete in
            #expect(complete)
            draft = voice.preview(draft)
        }
        #expect(draft == "Open Gosti.")
    }

    @Test func aProviderSaysWhatWentWrong() async {
        let voice = VoiceDraft()
        await voice.record { events in
            let recorder = Recorder(events)
            recorder.writesFinishedText = true
            recorder.failure = AssemblyAISession.Failure.badKey
            return recorder
        }
        await voice.finish(cleanup: true) { _ in Issue.record("Sent without text") }
        #expect(voice.problem == AssemblyAISession.Failure.badKey.localizedDescription)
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
