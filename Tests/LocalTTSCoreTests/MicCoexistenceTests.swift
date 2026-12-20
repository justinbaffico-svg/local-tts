import AVFoundation
import LocalTTSCore
import os
import XCTest

final class MicCoexistenceTests: XCTestCase {
    func testPlaybackPreservesDefaultDevicesAndAuthorizedCapture() async throws {
        let capture = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? AVAudioEngine() : nil
        let buffers = OSAllocatedUnfairLock(initialState: 0)
        defer {
            capture?.stop()
            capture?.inputNode.removeTap(onBus: 0)
        }
        if let capture {
            capture.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in
                buffers.withLock { $0 += 1 }
            }
            try capture.start()
            try await Task.sleep(for: .milliseconds(250))
        } else {
            print("TCC mic capture: not authorized in headless shell (skipped live input tap)")
        }

        let beforeCount = buffers.withLock { $0 }
        let before = AudioDeviceMonitor.currentSnapshot()
        let audio = AudioPlaybackController()
        defer { audio.stop() }
        let finished = expectation(description: "Playback drained with mic coexistence")
        let session = try audio.beginSession(sampleRate: 22_050) { _ in finished.fulfill() }
        audio.enqueueInt16PCM(sineWave(seconds: 0.7), generation: session)
        audio.finishStream(generation: session)
        XCTAssertTrue(audio.isEngineRunning)
        let during = AudioDeviceMonitor.currentSnapshot()
        await fulfillment(of: [finished], timeout: 3)
        let playbackEndCount = buffers.withLock { $0 }
        let after = AudioDeviceMonitor.currentSnapshot()
        XCTAssertEqual(before, during)
        XCTAssertEqual(before, after)
        XCTAssertFalse(audio.isEngineRunning)
        if capture != nil {
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertGreaterThan(beforeCount, 0)
            XCTAssertGreaterThan(playbackEndCount, beforeCount)
            XCTAssertGreaterThan(buffers.withLock { $0 }, playbackEndCount)
        }
    }
}
