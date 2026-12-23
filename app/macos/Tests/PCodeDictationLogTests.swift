import AppKit
import AVFoundation
import Foundation
import Testing
@testable import Pcode

/// The opt-in dictation log: what it keeps, what it never writes, and how it is cleared.
@MainActor
struct PCodeDictationLogTests {
    private final class Target: PCodeDictationTarget {
        let dictationTextView: NSTextView? = NSTextView()
        var settingText = false
        func focus() {}
        func dictationToast(_ text: String, seconds: TimeInterval) {}
        func submitCurrentDraft() {}
    }

    /// Reports a little audio when it starts, and "decouple from Gosti" when it finishes.
    private final class Engine: PCodeSpeechTranscribing {
        let events: PCodeSpeechEvents
        init(events: PCodeSpeechEvents) { self.events = events }
        func start() async throws {
            events.listening(true)
            events.audio?(PCodeDictationLogTests.audio())
        }
        func finish() async -> String { "decouple from Gosti" }
        func cancel() async {}
    }

    private nonisolated static func audio(frames: AVAudioFrameCount = 1600) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.int16ChannelData![0][i] = Int16(i % 100) }
        return buffer
    }

    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dictation-log-\(UUID().uuidString)")
    }

    private func names(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func entries(_ folder: URL) throws -> [PCodeDictationLog.Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try names(folder).filter { $0.hasSuffix(".json") }.map {
            try decoder.decode(PCodeDictationLog.Entry.self, from: Data(contentsOf: folder.appendingPathComponent($0)))
        }
    }

    private func entry(_ kept: String) -> PCodeDictationLog.Entry {
        let now = Date()
        return .init(id: PCodeDictationLog.newID(at: now), at: now, heard: kept, corrected: kept, kept: kept)
    }

    private func wait(_ dictation: PCodeDictation, for phase: PCodeDictation.Phase) async throws {
        for _ in 0..<200 where dictation.phase != phase { try await Task.sleep(for: .milliseconds(10)) }
        #expect(dictation.phase == phase)
    }

    @Test func keepsADictationItsAudioAndWhatWasSent() async throws {
        let cleanup = PCodeSpeechPreferences.shared.cleanup
        PCodeSpeechPreferences.shared.cleanup = false
        defer { PCodeSpeechPreferences.shared.cleanup = cleanup }
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = PCodeDictationLog(directory: folder, isEnabled: { true })
        let dictation = PCodeDictation(log: log) { Engine(events: $0) }
        let target = Target()

        dictation.begin(target)
        try await wait(dictation, for: .listening)
        try await Task.sleep(for: .milliseconds(50))
        dictation.finish()
        try await wait(dictation, for: .idle)
        await log.flush()
        var saved = try #require(try entries(folder).first)
        #expect(saved.heard == "decouple from Gosti")
        #expect(saved.suggested == nil)
        #expect(saved.sent == nil)

        let audio = folder.appendingPathComponent(saved.id + ".wav")
        #expect(try AVAudioFile(forReading: audio).length == 1600)
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        #expect(try mode(folder) == 0o700)
        #expect(try mode(audio) == 0o600)
        #expect(try mode(folder.appendingPathComponent(saved.id + ".json")) == 0o600)

        log.sent("Please decouple from Ghostty.", from: target)
        await log.flush()
        saved = try #require(try entries(folder).first)
        #expect(saved.sent == "Please decouple from Ghostty.")
    }

    @Test func writesNothingWhenOffOrCancelled() async throws {
        let folder = folder()
        for enabled in [false, true] {
            let log = PCodeDictationLog(directory: folder, isEnabled: { enabled })
            #expect((log.recording() == nil) == !enabled)
            let dictation = PCodeDictation(log: log) { Engine(events: $0) }
            let target = Target()
            dictation.begin(target)
            try await wait(dictation, for: .listening)
            if enabled { dictation.cancel() } else { dictation.finish() }
            try await wait(dictation, for: .idle)
            await log.flush()
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
        #expect(!PCodeSpeechPreferences(defaults: UserDefaults(suiteName: "PCodeDictationLogTests-\(UUID())")!).keepDictations)
    }

    @Test func onlyLinksTheMessageTheDictationWentInto() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = PCodeDictationLog(directory: folder, isEnabled: { true })
        let (one, other) = (Target(), Target())
        log.landed(entry("fix the build"), recording: .init(), in: one)
        log.sent("fix the build", from: other)
        log.sent("What is the weather?", from: one)  // nearly all of it was replaced
        log.sent("fix the build", from: one)
        await log.flush()
        #expect(try entries(folder).map(\.sent) == [nil])

        // Cleared, then something similar typed.
        log.landed(entry("why is the build slow"), recording: .init(), in: one)
        log.draftEmptied(one)
        log.sent("why is the test failing", from: one)
        await log.flush()
        #expect(try entries(folder).map(\.sent) == [nil, nil])

        // Moved to another project's composer, then sent there.
        log.landed(entry("open a pull request"), recording: .init(), in: one)
        log.moved(from: one, to: other)
        log.draftEmptied(one)
        log.sent("open a pull request", from: other)
        await log.flush()
        #expect(try entries(folder).compactMap(\.sent) == ["open a pull request"])
        #expect(!PCodeDictationLog.isPart("%", of: "anything"))
    }

    @Test func aFailedSaveStaysReported() async throws {
        let folder = folder()
        try Data().write(to: folder)  // a file where the folder should be
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = PCodeDictationLog(directory: folder, isEnabled: { true })
        log.landed(entry("fix the build"), recording: .init(), in: Target())
        log.refresh()
        await log.flush()
        for _ in 0..<100 where log.problem == nil { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(log.problem != nil)
    }

    @Test func deletingAllStaysDeleted() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = PCodeDictationLog(directory: folder, isEnabled: { true })
        let target = Target()
        let recording = PCodeDictationRecording()
        recording.append(Self.audio())
        log.landed(entry("fix the flaky test"), recording: recording, in: target)
        log.deleteAll()
        log.sent("fix the flaky test", from: target)
        await log.flush()
        #expect(names(folder).isEmpty)
    }

    @Test func dropsOldEntriesThenTheOldestPastTheLimit() throws {
        let folder = folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date()
        for (name, days) in [("1", 100.0), ("2", 5), ("3", 1)] {
            for type in ["json", "wav"] {
                let url = folder.appendingPathComponent("\(name).\(type)")
                try Data(count: 100).write(to: url)
                try FileManager.default.setAttributes(
                    [.modificationDate: now.addingTimeInterval(-days * 86400)], ofItemAtPath: url.path)
            }
        }
        try Data("keep".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        PCodeDictationLog.prune(folder, now: now)
        #expect(names(folder) == ["2.json", "2.wav", "3.json", "3.wav", "notes.txt"])
        PCodeDictationLog.prune(folder, now: now, maxBytes: 200)
        #expect(names(folder) == ["3.json", "3.wav", "notes.txt"])
    }
}
