import Foundation
@testable import LocalTTSCore
import os
import XCTest

final class PlaybackEnhancementsTests: XCTestCase {
    func testSegmenterPreservesUTF16RangesAndOrder() throws {
        let text = "  👩🏽‍💻 Café ready!\r\n\r\n\tThe café is open. 🎉\r\n次の文です。  "
        let segments = TextSegmenter.segment(text)
        XCTAssertGreaterThanOrEqual(segments.count, 3)
        XCTAssertEqual(segments.map(\.id), Array(segments.indices))
        var previousEnd = 0
        for segment in segments {
            let range = try XCTUnwrap(Range(segment.utf16Range, in: text))
            XCTAssertEqual(String(text[range]), segment.text)
            XCTAssertGreaterThanOrEqual(segment.utf16Range.location, previousEnd)
            XCTAssertEqual(segment.text, segment.text.trimmingCharacters(in: .whitespacesAndNewlines))
            previousEnd = NSMaxRange(segment.utf16Range)
        }
        XCTAssertEqual(segments.map(\.text).joined().filter { !$0.isWhitespace }, text.filter { !$0.isWhitespace })
        XCTAssertEqual(TextSegmenter.segment(""), [])
        XCTAssertEqual(TextSegmenter.segment(" \t\r\n\r\n"), [])
        XCTAssertEqual(TextSegmenter.segment(" 👩🏽‍💻 "), [SpeechSegment(
            id: 0, text: "👩🏽‍💻", utf16Range: NSRange(location: 1, length: "👩🏽‍💻".utf16.count)
        )])
        XCTAssertEqual(TextSegmenter.segment("Hello").map(\.text), ["Hello"])
    }

    func testSegmenterSplitsLongClausesWordsAndLargePastes() {
        let long = String(repeating: "word ", count: 46) + "clause, "
            + String(repeating: "more words ", count: 36) + "end."
        let clauses = TextSegmenter.segment(long)
        XCTAssertTrue(clauses.first?.text.hasSuffix("clause,") == true)
        XCTAssertTrue(clauses.allSatisfy { $0.text.count <= 320 })
        XCTAssertEqual(clauses.map(\.text).joined(separator: " "), long)

        let unbroken = String(repeating: "🚲", count: 70)
        let words = TextSegmenter.segment(unbroken, maxSegmentCharacters: 4)
        XCTAssertEqual(words.map(\.text.count), [40, 30])
        XCTAssertEqual(words.map(\.text).joined(), unbroken)

        let text = Array(repeating: "one two three four five six seven eight nine ten.", count: 200).joined(separator: "\r\n\r\n")
        let segments = TextSegmenter.segment(text)
        XCTAssertEqual(segments.flatMap { $0.text.split(whereSeparator: \.isWhitespace) }.count, 2_000)
        XCTAssertTrue(segments.allSatisfy { $0.text.count <= 320 })
        XCTAssertEqual(segments.last.map { NSMaxRange($0.utf16Range) }, text.utf16.count)
    }

    func testLiveRateChangeShortensPlayback() throws {
        let audio = AudioPlaybackController()
        let pcm = sineWave(seconds: 0.8)
        audio.setPlaybackRate(0.1)
        XCTAssertEqual(audio.playbackRate, 0.5)
        audio.setPlaybackRate(1)

        func play(changeRate: Bool) throws -> Duration {
            let done = expectation(description: "Playback drained")
            let elapsed = OSAllocatedUnfairLock(initialState: Duration.zero)
            let started = ContinuousClock.now
            let session = try audio.beginSession(sampleRate: 22_050) { _ in
                elapsed.withLock { $0 = started.duration(to: .now) }
                done.fulfill()
            }
            audio.enqueueInt16PCM(pcm, generation: session)
            audio.finishStream(generation: session)
            if changeRate {
                Thread.sleep(forTimeInterval: 0.08)
                XCTAssertTrue(audio.isEngineRunning)
                audio.setPlaybackRate(2)
                XCTAssertEqual(audio.playbackRate, 2)
            }
            wait(for: [done], timeout: 4)
            XCTAssertFalse(audio.isEngineRunning)
            return elapsed.withLock { $0 }
        }

        let normal = try play(changeRate: false)
        let fast = try play(changeRate: true)
        XCTAssertLessThan(fast + .milliseconds(150), normal, "Normal \(normal), live 2× \(fast)")
        XCTAssertEqual(audio.playbackRate, 2)
    }

    func testPauseKeepsScheduledBuffersAndSegmentCallbacksInOrder() throws {
        let audio = AudioPlaybackController()
        let done = expectation(description: "Playback resumed and drained")
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let session = try audio.beginSession(
            sampleRate: 22_050,
            onSegmentStarted: { _, index in events.withLock { $0.append("start \(index)") } },
            onSegmentCompleted: { _, index in events.withLock { $0.append("end \(index)") } },
            onFinished: { _ in done.fulfill() }
        )
        audio.enqueueInt16PCM(sineWave(seconds: 0.25), generation: session, segmentIndex: 0)
        audio.enqueueInt16PCM(Data(), generation: session, segmentIndex: 0, isSegmentEnd: true)
        audio.enqueueInt16PCM(sineWave(seconds: 0.25), generation: session, segmentIndex: 1, isSegmentEnd: true)
        audio.finishStream(generation: session)
        XCTAssertTrue(audio.pause())
        XCTAssertTrue(audio.isPaused)
        XCTAssertFalse(audio.pause())
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(events.withLock { $0 }, ["start 0"])
        audio.setPlaybackRate(1.5)
        XCTAssertEqual(audio.playbackRate, 1.5)
        XCTAssertTrue(try audio.resume())
        XCTAssertFalse(audio.isPaused)
        wait(for: [done], timeout: 4)
        XCTAssertEqual(events.withLock { $0 }, ["start 0", "end 0", "start 1", "end 1"])
        XCTAssertFalse(audio.isEngineRunning)
        XCTAssertFalse(try audio.resume())
    }

    @MainActor
    func testHighlightsAdvanceThroughOriginalTextAndClearAfterCompletionAndStop() async throws {
        try await withCoordinator(SyntheticVoiceEngine(seconds: 0.22)) { coordinator, _ in
            let text = "  First sentence.\r\n\r\nSecond sentence! Third sentence?  "
            coordinator.speak(text)
            XCTAssertEqual(coordinator.spokenText, text)
            XCTAssertEqual(coordinator.totalSegmentCount, 3)
            for (index, sentence) in ["First sentence.", "Second sentence!", "Third sentence?"].enumerated() {
                try await waitUntil("highlight \(index)") { coordinator.activeSegmentIndex == index }
                let highlight = try XCTUnwrap(coordinator.activeHighlightRange)
                XCTAssertEqual((text as NSString).substring(with: highlight), sentence)
            }
            try await waitUntil("natural completion") { coordinator.state == .idle }
            assertClearPosition(coordinator)

            coordinator.speak(text)
            try await waitUntil("playback starts again") { coordinator.state == .playing }
            coordinator.stop()
            XCTAssertEqual(coordinator.state, .stopped)
            assertClearPosition(coordinator)
        }
    }

    @MainActor
    func testPausedAndPlayingSkipAndSynchronousSpeechHook() async throws {
        try await withCoordinator(SyntheticVoiceEngine(seconds: 0.55)) { coordinator, _ in
            var beforeSpeech: [PlaybackCoordinator.State] = []
            coordinator.onBeforeSpeech = { [weak coordinator] in
                if let coordinator { beforeSpeech.append(coordinator.state) }
            }
            coordinator.speak("First sentence. Second sentence. Third sentence.")
            XCTAssertEqual(beforeSpeech, [.idle])
            try await waitUntil("first segment") { coordinator.activeSegmentIndex == 0 }
            coordinator.togglePauseResume()
            XCTAssertEqual(coordinator.state, .paused)
            let first = coordinator.activeHighlightRange
            XCTAssertNotNil(first)
            coordinator.skipToPreviousSegment()
            XCTAssertEqual(coordinator.activeHighlightRange, first)
            coordinator.skipToNextSegment()
            XCTAssertEqual(coordinator.state, .paused)
            XCTAssertEqual(coordinator.activeSegmentIndex, 1)
            XCTAssertNotEqual(coordinator.activeHighlightRange, first)
            coordinator.skipToPreviousSegment()
            XCTAssertEqual(coordinator.activeHighlightRange, first)
            XCTAssertEqual(beforeSpeech, [.idle])

            coordinator.togglePauseResume()
            XCTAssertEqual(beforeSpeech, [.idle, .paused])
            try await waitUntil("resume from selected segment") { coordinator.state == .playing }
            coordinator.skipToNextSegment()
            XCTAssertEqual(beforeSpeech, [.idle, .paused, .playing])
            XCTAssertEqual(coordinator.activeSegmentIndex, 1)
            try await waitUntil("playing from next segment") { coordinator.state == .playing }
            coordinator.skipToPreviousSegment()
            XCTAssertEqual(coordinator.activeSegmentIndex, 0)
            XCTAssertEqual(beforeSpeech, [.idle, .paused, .playing, .playing])
        }
    }

    @MainActor
    func testOutputChangeRecoversFromActiveSegmentAndWhilePaused() async throws {
        let engine = SyntheticVoiceEngine(seconds: 0.36)
        try await withCoordinator(engine) { coordinator, defaults in
            XCTAssertTrue(coordinator.autoResumeOnOutputChange)
            coordinator.autoResumeOnOutputChange = true
            XCTAssertTrue(defaults.bool(forKey: "autoResumeOnOutputChange"))
            coordinator.speak("First sentence. Second sentence.")
            try await waitUntil("second segment") { coordinator.activeSegmentIndex == 1 }
            coordinator.audioController.simulateConfigurationChangeForTesting()
            try await waitUntil("output change recognized") { coordinator.state == .synthesizing }
            XCTAssertTrue(coordinator.statusDetail?.contains("resuming") == true)
            try await waitUntil("automatic recovery") { coordinator.state == .playing }
            XCTAssertEqual(coordinator.activeSegmentIndex, 1)
            XCTAssertEqual(engine.requests.map(\.text), ["First sentence.", "Second sentence.", "Second sentence."])

            coordinator.pause()
            let previousHighlight = coordinator.activeHighlightRange
            coordinator.audioController.simulateConfigurationChangeForTesting()
            try await waitUntil("paused output change") { coordinator.statusDetail?.contains("press Resume") == true }
            XCTAssertEqual(coordinator.state, .paused)
            XCTAssertEqual(coordinator.activeHighlightRange, previousHighlight)
            XCTAssertFalse(coordinator.audioController.isEngineRunning)
            coordinator.resume()
            try await waitUntil("recovery on resume") { coordinator.state == .playing }
            XCTAssertEqual(coordinator.activeSegmentIndex, 1)
            try await waitUntil("recovered playback completes") { coordinator.state == .idle }
            assertClearPosition(coordinator)
        }
    }

    @MainActor
    func testOutputChangeRecoveryLimitAndOptOut() async throws {
        try await withCoordinator(SyntheticVoiceEngine(seconds: 1)) { coordinator, defaults in
            coordinator.speak("A long segment.")
            for _ in 0..<2 {
                try await waitUntil("playing before output change") { coordinator.state == .playing }
                coordinator.audioController.simulateConfigurationChangeForTesting()
                try await waitUntil("output recovery scheduled") { coordinator.state == .synthesizing }
            }
            try await waitUntil("playing after second recovery") { coordinator.state == .playing }
            coordinator.audioController.simulateConfigurationChangeForTesting()
            try await waitUntil("recovery limit reached") { coordinator.lastError != nil }
            XCTAssertEqual(coordinator.lastError?.title, "Audio Output Kept Changing")
            XCTAssertEqual(coordinator.lastError?.action, .retryPlayback)
            XCTAssertFalse(coordinator.audioController.isEngineRunning)
            assertClearPosition(coordinator)

            coordinator.autoResumeOnOutputChange = false
            XCTAssertEqual(defaults.object(forKey: "autoResumeOnOutputChange") as? Bool, false)
            coordinator.speak("A new segment.")
            try await waitUntil("playing with recovery disabled") { coordinator.state == .playing }
            coordinator.audioController.simulateConfigurationChangeForTesting()
            try await waitUntil("stopped on output change") { coordinator.state == .stopped }
            XCTAssertEqual(coordinator.statusDetail, "Output changed — playback stopped")

            // Opt-out must also stop playback when an output change happens while paused.
            coordinator.speak("Paused opt-out segment.")
            try await waitUntil("playing before pause") { coordinator.state == .playing }
            coordinator.pause()
            XCTAssertEqual(coordinator.state, .paused)
            coordinator.audioController.simulateConfigurationChangeForTesting()
            try await waitUntil("stopped on paused output change") { coordinator.state == .stopped }
            XCTAssertEqual(coordinator.statusDetail, "Output changed — playback stopped")
        }
    }

    @MainActor
    func testOutputChangeBurstCoalescesInsideDebounceWindow() async throws {
        try await withCoordinator(SyntheticVoiceEngine(seconds: 1)) { coordinator, _ in
            coordinator.speak("A steady segment.")
            try await waitUntil("playing before burst") { coordinator.state == .playing }
            coordinator.audioController.simulateConfigurationChangeForTesting()
            try await waitUntil("first recovery scheduled") { coordinator.state == .synthesizing }
            // Additional changes inside the 200 ms debounce window must coalesce rather than trip the 2-in-5s cap.
            coordinator.audioController.simulateConfigurationChangeForTesting()
            coordinator.audioController.simulateConfigurationChangeForTesting()
            try await waitUntil("burst coalesces and resumes") { coordinator.state == .playing }
            XCTAssertNil(coordinator.lastError)
        }
    }

    @MainActor
    func testExternalSpeechUsesFIFOAndKeepsOverridesLocal() async throws {
        let engine = SyntheticVoiceEngine(seconds: 0.38)
        try await withCoordinator(engine) { coordinator, defaults in
            coordinator.speed = 1.25
            var beforeSpeechCount = 0
            coordinator.onBeforeSpeech = { beforeSpeechCount += 1 }
            let originalVoice = coordinator.selectedVoiceID
            coordinator.speak("Editor text.")
            XCTAssertEqual(beforeSpeechCount, 1)
            coordinator.speakExternal("First inbox item.", speedOverride: 0.75, voiceIDOverride: "alternate",
                                      interrupt: false, sourceLabel: "First inbox")
            coordinator.speakExternal("Second inbox item.", interrupt: false, sourceLabel: "Second inbox")
            XCTAssertEqual(beforeSpeechCount, 1)
            XCTAssertEqual(coordinator.spokenText, "Editor text.")

            try await waitUntil("first inbox item") {
                coordinator.state == .playing && coordinator.statusDetail == "Speaking from First inbox"
            }
            XCTAssertEqual(beforeSpeechCount, 2)
            XCTAssertNil(coordinator.activeHighlightRange)
            XCTAssertEqual(coordinator.audioController.playbackRate, 0.75)
            XCTAssertEqual(coordinator.speed, 1.25)
            XCTAssertEqual(defaults.double(forKey: "speed"), 1.25)
            XCTAssertEqual(coordinator.selectedVoiceID, originalVoice)
            XCTAssertEqual(defaults.string(forKey: "selectedVoiceID"), originalVoice)

            try await waitUntil("second inbox item") {
                coordinator.state == .playing && coordinator.statusDetail == "Speaking from Second inbox"
            }
            XCTAssertEqual(beforeSpeechCount, 3)
            XCTAssertEqual(coordinator.audioController.playbackRate, 1.25)
            try await waitUntil("external queue drains") { coordinator.state == .idle }
            XCTAssertEqual(engine.requests.map(\.text), ["Editor text.", "First inbox item.", "Second inbox item."])
            XCTAssertEqual(engine.requests.map(\.voice.id), [originalVoice, "alternate", originalVoice])
            XCTAssertEqual(engine.requests.map(\.speed), [1, 1, 1])
            assertClearPosition(coordinator)

            coordinator.speakExternal("Immediate inbox item.")
            XCTAssertEqual(beforeSpeechCount, 4)
            XCTAssertEqual(coordinator.statusDetail, "Speaking from Background Inbox")
        }
    }

    @MainActor
    func testLookaheadWaitsWhilePausedAndCancellationReleasesIt() async throws {
        let engine = SyntheticVoiceEngine(seconds: 0.6)
        try await withCoordinator(engine) { coordinator, _ in
            coordinator.speak(String(repeating: "Another sentence. ", count: 30))
            try await waitUntil("initial playback") { coordinator.state == .playing }
            coordinator.pause()
            try await waitUntil("lookahead fills") { engine.requests.count == 3 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(engine.requests.count, 3)
            coordinator.stop()
            coordinator.speak("New speech.")
            try await waitUntil("new speech plays") { coordinator.state == .playing }
            XCTAssertEqual(engine.requests.map(\.text), ["Another sentence.", "Another sentence.", "Another sentence.", "New speech."])
        }
    }

    @MainActor
    func testNoModelStartupShowsSetupAction() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = PiperEngine(modelsDirectories: [directory], includeDevWorkspaceFallback: false)
        XCTAssertTrue(engine.availableVoices().isEmpty)
        try await withCoordinator(engine) { coordinator, _ in
            XCTAssertTrue(coordinator.needsModelSetup)
            coordinator.speak("Hello")
            XCTAssertEqual(coordinator.lastError?.title, "No Voice Model Installed")
            XCTAssertEqual(coordinator.lastError?.action, .openModelSetup)
            assertClearPosition(coordinator)
        }
    }

    func testPiperValidatesConfigsAndHonorsExplicitModelLinks() throws {
        let (installed, _) = try installedPiper()
        let voice = try XCTUnwrap(installed.availableVoices().first { $0.id == "en_US-joe-medium" })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = directory.appendingPathComponent("en_US-linked-test-medium.onnx")
        let config = model.appendingPathExtension("json")
        try FileManager.default.createSymbolicLink(at: model, withDestinationURL: voice.modelPath)
        let linked = PiperEngine(linkedModelURLsProvider: { [model] }, includeDevWorkspaceFallback: false)
        XCTAssertFalse(linked.availableVoices().contains { $0.modelPath == model })
        try FileManager.default.copyItem(at: voice.configPath, to: config)
        let validated = try PiperEngine.validateVoiceConfig(at: config)
        XCTAssertEqual(validated.sampleRate, voice.sampleRate)
        XCTAssertEqual(validated.phonemeType, "espeak")
        XCTAssertTrue(linked.availableVoices().contains { $0.modelPath == model })
        let overridden = PiperEngine(modelsDirectories: [], linkedModelURLsProvider: { [model] })
        XCTAssertTrue(overridden.availableVoices().isEmpty)

        try Data(#"{"audio":{"sample_rate":22050},"num_symbols":256,"num_speakers":1,"espeak":{"voice":"en-us"},"phoneme_id_map":{"_":[0]}}"#.utf8).write(to: config)
        XCTAssertEqual(try PiperEngine.validateVoiceConfig(at: config).phonemeType, "espeak")
        for invalid in [
            #"{"audio":{"sample_rate":200000},"num_symbols":256,"num_speakers":1,"espeak":{"voice":"en-us"},"phoneme_id_map":{"_":[0]}}"#,
            #"{"audio":{"sample_rate":"22050"},"num_symbols":256,"num_speakers":1,"espeak":{"voice":"en-us"},"phoneme_id_map":{"_":[0]}}"#,
            #"{"audio":{"sample_rate":22050},"num_symbols":256,"num_speakers":1,"espeak":{"voice":"en-us"},"phoneme_id_map":{}}"#,
            #"{"audio":{"sample_rate":22050},"num_symbols":256,"num_speakers":1,"espeak":{"voice":"en-us"},"phoneme_type":"downloadable","phoneme_id_map":{"_":[0]}}"#,
            #"{"audio":{"sample_rate":22050},"num_speakers":1,"espeak":{"voice":"en-us"},"phoneme_id_map":{"_":[0]}}"#,
            #"{"audio":{"sample_rate":22050},"num_symbols":256,"espeak":{"voice":"en-us"},"phoneme_id_map":{"_":[0]}}"#,
            #"{"audio":{"sample_rate":22050},"num_symbols":256,"num_speakers":1,"phoneme_id_map":{"_":[0]}}"#
        ] {
            try Data(invalid.utf8).write(to: config)
            XCTAssertThrowsError(try PiperEngine.validateVoiceConfig(at: config))
        }
        XCTAssertFalse(linked.availableVoices().contains { $0.modelPath == model })
    }

    @MainActor
    func testInstalledPiperPlaysAtNativeSynthesisSpeedWithLiveRate() async throws {
        let (engine, _) = try installedPiper()
        try await withCoordinator(engine) { coordinator, _ in
            coordinator.speak("Offline speech uses Piper. The speed control changes audio as it plays.")
            try await waitUntil("Piper audio starts") { coordinator.state == .playing }
            coordinator.speed = 2
            XCTAssertEqual(coordinator.audioController.playbackRate, 2)
            XCTAssertEqual(coordinator.state, .playing)
            try await waitUntil("Piper finishes") { coordinator.state == .idle }
            XCTAssertGreaterThan(coordinator.lastMetrics?.audioDurationSeconds ?? 0, 0)
            XCTAssertNotNil(coordinator.lastMetrics?.piperPID)
        }
    }

    @MainActor
    private func withCoordinator(
        _ engine: any TTSEngine, operation: @MainActor (PlaybackCoordinator, UserDefaults) async throws -> Void
    ) async throws {
        let suite = "com.localtts.tests.enhancements.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = PlaybackCoordinator(registry: EngineRegistry(engines: [engine]), userDefaults: defaults)
        defer {
            coordinator.shutdown()
            defaults.removePersistentDomain(forName: suite)
        }
        try await operation(coordinator, defaults)
    }

    @MainActor
    private func waitUntil(_ description: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for \(description)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func assertClearPosition(_ coordinator: PlaybackCoordinator, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(coordinator.activeHighlightRange, file: file, line: line)
        XCTAssertNil(coordinator.activeSegmentIndex, file: file, line: line)
        XCTAssertEqual(coordinator.totalSegmentCount, 0, file: file, line: line)
    }
}

private final class SyntheticVoiceEngine: TTSEngine {
    let descriptor = TTSEngineDescriptor(id: "sine", displayName: "Sine Wave", licenseSummary: "",
                                         isAvailable: true, statusNote: "")
    private let pcm: Data
    private let submitted = OSAllocatedUnfairLock(initialState: [SynthesisRequest]())

    var requests: [SynthesisRequest] { submitted.withLock { $0 } }

    init(seconds: Double) { pcm = sineWave(seconds: seconds) }

    func availableVoices() -> [TTSVoice] {
        let unused = URL(fileURLWithPath: "/dev/null")
        return ["default", "alternate"].map { id in
            TTSVoice(id: id, displayName: id, engineID: descriptor.id, language: "en", quality: "",
                     sampleRate: 22_050, modelPath: unused, configPath: unused, licenseSummary: "")
        }
    }

    func synthesizeStream(_ request: SynthesisRequest) -> AsyncThrowingStream<TTSAudioChunk, Error> {
        submitted.withLock { $0.append(request) }
        let format = AudioStreamFormat(sampleRate: 22_050, channels: 1)
        return AsyncThrowingStream { continuation in
            continuation.yield(TTSAudioChunk(pcmData: pcm, format: format, isFinal: false))
            continuation.yield(TTSAudioChunk(pcmData: Data(), format: format, isFinal: true))
            continuation.finish()
        }
    }
}
