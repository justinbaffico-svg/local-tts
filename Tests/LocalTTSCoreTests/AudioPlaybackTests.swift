import Foundation
@testable import LocalTTSCore
import XCTest

final class AudioPlaybackTests: XCTestCase {
    func testNaturalCompletionTearsDownEngine() throws {
        let audio = AudioPlaybackController()
        let finished = expectation(description: "Audio drained")
        let session = try audio.beginSession(sampleRate: 22_050) { _ in
            XCTAssertFalse(audio.isEngineRunning)
            finished.fulfill()
        }
        audio.enqueueInt16PCM(sineWave(seconds: 0.25), generation: session)
        audio.finishStream(generation: session)
        XCTAssertTrue(audio.isEngineRunning)
        wait(for: [finished], timeout: 3)
        XCTAssertFalse(audio.isEngineRunning)
    }

    func testStopIsImmediate() throws {
        let audio = AudioPlaybackController()
        let session = try audio.beginSession(sampleRate: 22_050) { _ in
            XCTFail("An interrupted session should not finish naturally.")
        }
        audio.enqueueInt16PCM(sineWave(seconds: 2), generation: session)
        audio.finishStream(generation: session)
        XCTAssertTrue(audio.isEngineRunning)
        let start = ContinuousClock.now
        audio.stop()
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(250))
        XCTAssertFalse(audio.isEngineRunning)
    }

    func testRapidRetriggerIgnoresObsoleteCallbacksAndChunks() throws {
        let audio = AudioPlaybackController()
        let first = try audio.beginSession(sampleRate: 22_050) { _ in XCTFail("Superseded session finished.") }
        audio.enqueueInt16PCM(sineWave(seconds: 1), generation: first)
        audio.finishStream(generation: first)
        let finished = expectation(description: "Second session drained")
        let second = try audio.beginSession(sampleRate: 24_000) { _ in finished.fulfill() }
        XCTAssertNotEqual(first, second)
        audio.enqueueInt16PCM(sineWave(seconds: 1), generation: first)
        audio.finishStream(generation: first)
        audio.enqueueInt16PCM(sineWave(seconds: 0.15, rate: 24_000), generation: second)
        audio.finishStream(generation: second)
        wait(for: [finished], timeout: 3)
        XCTAssertFalse(audio.isEngineRunning)
    }

    func testProductionSourcesAreOutputOnly() throws {
        for target in ["LocalTTSCore", "LocalTTSUI"] {
            let directory = repoRoot.appendingPathComponent("Sources/\(target)")
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
            let sources = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            XCTAssertFalse(sources.isEmpty)
            for source in sources {
                let text = try String(contentsOf: source, encoding: .utf8)
                for forbidden in ["inputNode", "NSMicrophoneUsageDescription"] {
                    XCTAssertFalse(text.contains(forbidden), "\(source.lastPathComponent) contains \(forbidden)")
                }
            }
        }
    }

    @MainActor
    func testConfigurationChangeStopsPlaybackCleanly() async throws {
        let (engine, _) = try installedPiper()
        let suiteName = "com.localtts.tests.configchange.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let coordinator = PlaybackCoordinator(registry: EngineRegistry(engines: [engine]), userDefaults: defaults)
        coordinator.autoResumeOnOutputChange = false
        defer { coordinator.shutdown() }
        coordinator.speak(String(repeating: "Testing audio engine configuration change handling. ", count: 12))
        let waitStart = ContinuousClock.now
        while coordinator.state != .playing, ContinuousClock.now - waitStart < .seconds(5) {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(coordinator.state, .playing)
        coordinator.audioController.simulateConfigurationChangeForTesting()
        let stopWait = ContinuousClock.now
        while coordinator.state != .stopped, ContinuousClock.now - stopWait < .seconds(2) {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(coordinator.state, .stopped)
        XCTAssertFalse(coordinator.audioController.isEngineRunning)
    }
}

func sineWave(seconds: Double, rate: Double = 22_050) -> Data {
    var data = Data(capacity: Int(seconds * rate) * 2)
    for index in 0..<Int(seconds * rate) {
        let sample = Int16(1000 * sin(2 * .pi * 440 * Double(index) / rate))
        let bits = UInt16(bitPattern: sample)
        data.append(UInt8(truncatingIfNeeded: bits))
        data.append(UInt8(bits >> 8))
    }
    return data
}
