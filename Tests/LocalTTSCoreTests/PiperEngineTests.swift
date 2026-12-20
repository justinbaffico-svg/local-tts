import Foundation
import LocalTTSCore
import os
import XCTest

final class PiperEngineTests: XCTestCase {
    func testLengthScale() {
        XCTAssertEqual(PiperEngine.lengthScale(forSpeed: 0), 2)
        XCTAssertEqual(PiperEngine.lengthScale(forSpeed: 1.25), 0.8)
        XCTAssertEqual(PiperEngine.lengthScale(forSpeed: 10), 0.5)
    }

    func testNormalizeText() {
        XCTAssertEqual(PiperEngine.normalizeText("  First\r\n\r\n \r\nSecond\rThird  "), "First\n\nSecond\nThird")
        XCTAssertEqual(PiperEngine.normalizeText(" \r\n\t"), "")
    }

    func testRegistry() {
        let registry = EngineRegistry()
        XCTAssertEqual(registry.engines.map { $0.descriptor.id }, ["piper", "kokoro"])
        XCTAssertEqual(registry.engine(withID: "kokoro")?.descriptor.isAvailable, false)
        XCTAssertEqual(registry.engine(withID: "kokoro")?.availableVoices(), [])
        XCTAssertNil(registry.engine(withID: "missing"))
        if registry.engine(withID: "piper")?.descriptor.isAvailable == true {
            XCTAssertEqual(registry.defaultAvailableEngine?.descriptor.id, "piper")
        } else {
            XCTAssertNil(registry.defaultAvailableEngine)
        }
    }

    func testInstalledVoicesAndLicenses() throws {
        let (engine, _) = try installedPiper()
        let voices = engine.availableVoices()
        XCTAssertEqual(voices.first?.id, "en_US-ljspeech-medium")
        XCTAssertEqual(voices.first?.licenseSummary.lowercased(), "public domain")
        XCTAssertEqual(voices.first { $0.id == "en_US-joe-medium" }?.licenseSummary.lowercased(), "cc0")
    }

    func testRealSynthesisProducesAudibleWholeSamples() async throws {
        let (engine, voice) = try installedPiper()
        var squareSum = 0.0
        var samples = 0
        var sawFinal = false
        let request = SynthesisRequest(text: "Local speech should sound clear and natural.", voice: voice, speed: 1)
        for try await chunk in engine.synthesizeStream(request) {
            XCTAssertFalse(sawFinal)
            XCTAssertEqual(chunk.format, AudioStreamFormat(sampleRate: 22_050, channels: 1))
            XCTAssertTrue(chunk.pcmData.count.isMultiple(of: 2))
            let bytes = Array(chunk.pcmData)
            for index in stride(from: 0, to: bytes.count - 1, by: 2) {
                let bits = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
                let sample = Double(Int16(bitPattern: bits)) / 32768
                squareSum += sample * sample
                samples += 1
            }
            sawFinal = chunk.isFinal
        }
        XCTAssertTrue(sawFinal)
        XCTAssertGreaterThan(samples, 0)
        XCTAssertGreaterThan(sqrt(squareSum / Double(max(samples, 1))), 0.005)
    }

    func testSpeedChangesAudioLength() async throws {
        let (engine, voice) = try installedPiper()
        func byteCount(speed: Double) async throws -> Int {
            let request = SynthesisRequest(text: "The longer passage makes the speech speed difference clear.",
                                           voice: voice, speed: speed)
            var bytes = 0
            for try await chunk in engine.synthesizeStream(request) { bytes += chunk.pcmData.count }
            return bytes
        }
        let fast = try await byteCount(speed: 1.5)
        let slow = try await byteCount(speed: 0.8)
        XCTAssertGreaterThan(fast, 0)
        XCTAssertLessThan(fast, slow)
    }

    func testCancellationReapsPiperWithLargeInput() async throws {
        let (engine, voice) = try installedPiper()
        let firstAudio = OSAllocatedUnfairLock(initialState: false)
        let text = String(repeating: "This long passage keeps the synthesis process busy.\n", count: 2000)
        let request = SynthesisRequest(text: text, voice: voice, speed: 1)
        let task = Task {
            for try await chunk in engine.synthesizeStream(request) {
                try Task.checkCancellation()
                if !chunk.pcmData.isEmpty { firstAudio.withLock { $0 = true } }
            }
        }
        defer { task.cancel() }
        let wait = ContinuousClock.now
        while !firstAudio.withLock({ $0 }), ContinuousClock.now - wait < .seconds(5) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(firstAudio.withLock { $0 })
        XCTAssertFalse(try piperChildren().isEmpty)
        let stop = ContinuousClock.now
        task.cancel()
        _ = await task.result
        while try !piperChildren().isEmpty, ContinuousClock.now - stop < .milliseconds(900) {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(try piperChildren(), [])
        XCTAssertLessThan(ContinuousClock.now - stop, .seconds(1))
    }

    @MainActor
    func testCoordinatorShutdownReapsPiper() async throws {
        let (engine, _) = try installedPiper()
        let suiteName = "com.localtts.tests.shutdown.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let coordinator = PlaybackCoordinator(registry: EngineRegistry(engines: [engine]), userDefaults: defaults)
        let text = String(repeating: "This long passage keeps the synthesis process active during shutdown.\n", count: 400)
        coordinator.speak(text)
        let waitStart = ContinuousClock.now
        while coordinator.state != .playing, ContinuousClock.now - waitStart < .seconds(5) {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(coordinator.state, .playing)
        coordinator.shutdown()
        XCTAssertEqual(coordinator.state, .stopped)
        XCTAssertFalse(coordinator.audioController.isEngineRunning)
        let reapDeadline = ContinuousClock.now + .seconds(1)
        while try !piperChildren().isEmpty, ContinuousClock.now < reapDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(try piperChildren(), [])
    }
}

let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

func installedPiper() throws -> (PiperEngine, TTSVoice) {
    let executable = repoRoot.appendingPathComponent(".venv/bin/piper-tts")
    let models = repoRoot.appendingPathComponent("models/piper")
    guard FileManager.default.fileExists(atPath: executable.path), FileManager.default.fileExists(atPath: models.path) else {
        throw XCTSkip("The local Piper executable or model directory is missing.")
    }
    let engine = PiperEngine(piperExecutableURL: executable, modelsDirectories: [models])
    return (engine, try XCTUnwrap(engine.availableVoices().first { $0.id == "en_US-ljspeech-medium" }))
}

private func piperChildren() throws -> [String] {
    let command = Process()
    let pipe = Pipe()
    command.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    command.arguments = ["-f", "-P", String(getpid()), "piper"]
    command.standardOutput = pipe
    try command.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    command.waitUntilExit()
    XCTAssertTrue([0, 1].contains(command.terminationStatus))
    return String(decoding: output, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
}
