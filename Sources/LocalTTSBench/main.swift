import AVFoundation
import Darwin
import Foundation
import LocalTTSCore
import os

private struct BenchError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct ResourcePeaks: Codable {
    var childRSSMiB = 0.0
    var childCPUPercent = 0.0
    var hostRSSMiB = 0.0
    var samples = 0
}

private final class ProcessSampler: Sendable {
    private struct State {
        var peaks = ResourcePeaks()
        var previousCPU: UInt64?
        var previousTime: UInt64?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "com.localtts.bench.sampler", qos: .utility)
    private let timer: any DispatchSourceTimer

    init(pid: Int32) {
        timer = DispatchSource.makeTimerSource(queue: queue)
        let state = self.state
        timer.setEventHandler {
            var info = rusage_info_v0()
            let found = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V0, $0) == 0
                }
            }
            // proc_pid_rusage reports CPU time in Mach ticks.
            let now = mach_absolute_time()
            let hostRSS = Self.hostRSS()
            let cpuTime = info.ri_user_time + info.ri_system_time
            let childRSS = Double(info.ri_resident_size) / 1_048_576
            state.withLock { state in
                state.peaks.hostRSSMiB = max(state.peaks.hostRSSMiB, hostRSS)
                guard found else { return }
                state.peaks.samples += 1
                state.peaks.childRSSMiB = max(state.peaks.childRSSMiB, childRSS)
                if let oldCPU = state.previousCPU, let oldTime = state.previousTime,
                   cpuTime >= oldCPU, now > oldTime {
                    state.peaks.childCPUPercent = max(
                        state.peaks.childCPUPercent, 100 * Double(cpuTime - oldCPU) / Double(now - oldTime)
                    )
                }
                state.previousCPU = cpuTime
                state.previousTime = now
            }
        }
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
        timer.activate()
    }

    func finish() -> ResourcePeaks {
        timer.cancel()
        queue.sync {}
        let hostRSS = Self.hostRSS()
        return state.withLock { state in
            state.peaks.hostRSSMiB = max(state.peaks.hostRSSMiB, hostRSS)
            return state.peaks
        }
    }

    deinit { timer.cancel() }

    private static func hostRSS() -> Double {
        var info = mach_task_basic_info()
        var size = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &size)
            }
        }
        return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }
}

private struct BenchResult: Codable {
    let caseName: String
    let speed: Double
    let timeToFirstAudioMs: Double
    let totalSynthesisMs: Double
    let audioDurationSeconds: Double
    let realTimeFactor: Double
    let byteCount: Int
    let piperPID: Int32
    let resources: ResourcePeaks
    let playback: String
}

private let shortText = "Local speech starts quickly and keeps your text on this Mac."
private let mediumText = """
    A field recording starts with a few quiet seconds before the first note. Listen for the space between     phrases and check whether words stay clear at a higher speed. Then stop playback and confirm the output     is ready for another short passage.
    """
private let longText = """
    Before the first passengers arrived, Mara took a map from the station wall and spread it on a wooden     bench. The northern route passed a river, two orchards, and a village with a blue clock tower.     She traced the longer route with her finger and listened for the sound of a train under the roof.     Across the platform, a porter closed a heavy door and set a crate beside the ticket window.     When the train finally arrived, Mara folded the map carefully into quarters. She stepped into the     carriage, found a seat by the window, and watched the busy station give way to rows of young trees.     Beyond the orchards, the river followed the tracks toward the hills.
    """

private func elapsedMs(since start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

private func synthesize(
    _ name: String, text: String, engine: PiperEngine, voice: TTSVoice, speed: Double,
    audio: AudioPlaybackController?, playbackLimit: Double,
    duringPlayback: (@Sendable () -> Void)? = nil
) async throws -> BenchResult {
    let request = SynthesisRequest(text: text, voice: voice, speed: speed)
    let resources = OSAllocatedUnfairLock(initialState: Optional<(Int32, ProcessSampler)>.none)
    let completed = OSAllocatedUnfairLock(initialState: false)
    let start = DispatchTime.now().uptimeNanoseconds
    var first: Double?
    var playbackStart = start
    var generation: UInt64?
    var totalBytes = 0
    var queuedFrames = 0
    let maximumFrames = Int(playbackLimit * voice.sampleRate)
    defer { audio?.stop() }

    for try await chunk in engine.synthesizeStream(request, onProcessStarted: { pid in
        resources.withLock { $0 = (pid, ProcessSampler(pid: pid)) }
    }) {
        guard !chunk.pcmData.isEmpty else { continue }
        if first == nil {
            if let audio {
                generation = try audio.beginSession(sampleRate: chunk.format.sampleRate) { _ in
                    completed.withLock { $0 = true }
                }
                playbackStart = DispatchTime.now().uptimeNanoseconds
                if queuedFrames < maximumFrames {
                    let frames = min(maximumFrames - queuedFrames, chunk.pcmData.count / 2)
                    audio.enqueueInt16PCM(Data(chunk.pcmData.prefix(2 * frames)), generation: generation!)
                    queuedFrames += frames
                }
                first = elapsedMs(since: start)
                duringPlayback?()
            } else {
                first = elapsedMs(since: start)
            }
        } else if let audio, let generation, queuedFrames < maximumFrames {
            let frames = min(maximumFrames - queuedFrames, chunk.pcmData.count / 2)
            audio.enqueueInt16PCM(Data(chunk.pcmData.prefix(2 * frames)), generation: generation)
            queuedFrames += frames
        }
        totalBytes += chunk.pcmData.count
    }
    let total = elapsedMs(since: start)
    guard let first, let (pid, sampler) = resources.withLock({ $0 }) else {
        throw BenchError("Piper did not produce audio.")
    }
    let peaks = sampler.finish()
    let duration = Double(totalBytes) / (2 * voice.sampleRate)
    if let generation, let audio {
        audio.finishStream(generation: generation)
        while !completed.withLock({ $0 }) && elapsedMs(since: playbackStart) < (playbackLimit + 3) * 1000 {
            if !audio.isEngineRunning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard completed.withLock({ $0 }), !audio.isEngineRunning else {
            throw BenchError("Playback ended before its queued audio finished.")
        }
    }
    let playback: String
    if audio == nil { playback = "disabled" }
    else if totalBytes / 2 > queuedFrames { playback = "capped at \(Int(playbackLimit)) seconds" }
    else { playback = "complete" }
    return BenchResult(caseName: name, speed: speed, timeToFirstAudioMs: first, totalSynthesisMs: total,
                       audioDurationSeconds: duration, realTimeFactor: total / (duration * 1000), byteCount: totalBytes,
                       piperPID: pid, resources: peaks, playback: playback)
}

private func synthesisBenchmark(engine: PiperEngine, voice: TTSVoice, noAudio: Bool) async throws {
    var results: [BenchResult] = []
    let audio = noAudio ? nil : AudioPlaybackController()
    print("Case       Speed     TTFA ms   Synth ms   Audio s     RTF   Piper MiB   CPU %   Host MiB   Playback")
    for (name, text) in [("short", shortText), ("medium", mediumText), ("long", longText)] {
        for speed in [1.0, 1.25] {
            let result = try await synthesize(name, text: text, engine: engine, voice: voice, speed: speed,
                                              audio: audio, playbackLimit: 8)
            results.append(result)
            let summary = String(format: "%5.2fx %10.1f %10.1f %9.2f %7.3f %11.1f %7.1f %10.1f",
                                 result.speed, result.timeToFirstAudioMs, result.totalSynthesisMs,
                                 result.audioDurationSeconds, result.realTimeFactor,
                                 result.resources.childRSSMiB, result.resources.childCPUPercent, result.resources.hostRSSMiB)
            print(name.padding(toLength: 10, withPad: " ", startingAt: 0) + summary + "   " + result.playback)
        }
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    print("SYNTHESIS_JSON " + String(decoding: try encoder.encode(results), as: UTF8.self))
}

private func piperChildren() throws -> [String] {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    process.arguments = ["-f", "-P", String(getpid()), "piper"]
    process.standardOutput = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 || process.terminationStatus == 1 else {
        throw BenchError("Could not enumerate Piper child processes.")
    }
    return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
}

private func stopBenchmark(engine: PiperEngine, voice: TTSVoice) async throws {
    let audio = AudioPlaybackController()
    let started = OSAllocatedUnfairLock(initialState: false)
    let text = String(repeating: longText + "\n", count: 100)
    let task = Task {
        var generation: UInt64?
        let request = SynthesisRequest(text: text, voice: voice, speed: 1)
        for try await chunk in engine.synthesizeStream(request) {
            try Task.checkCancellation()
            guard !chunk.pcmData.isEmpty else { continue }
            if generation == nil {
                generation = try audio.beginSession(sampleRate: chunk.format.sampleRate) { _ in }
                started.withLock { $0 = true }
            }
            if let generation { audio.enqueueInt16PCM(chunk.pcmData, generation: generation) }
        }
        if let generation { audio.finishStream(generation: generation) }
    }
    defer {
        task.cancel()
        audio.stop()
    }
    let waitStart = DispatchTime.now().uptimeNanoseconds
    while !started.withLock({ $0 }) {
        guard elapsedMs(since: waitStart) < 5000 else { throw BenchError("Timed out waiting for first audio.") }
        try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(350))
    let stopStart = DispatchTime.now().uptimeNanoseconds
    task.cancel()
    audio.stop()
    let stopMs = elapsedMs(since: stopStart)
    _ = await task.result
    while try !piperChildren().isEmpty, elapsedMs(since: stopStart) < 900 {
        try await Task.sleep(for: .milliseconds(20))
    }
    let reapMs = elapsedMs(since: stopStart)
    let children = try piperChildren()
    print(String(format: "Stop: audio %.2f ms, piper reaped %.2f ms, engine running: %@, lingering Piper children: %d",
                 stopMs, reapMs, audio.isEngineRunning.description, children.count))
    guard stopMs < 250, !audio.isEngineRunning, children.isEmpty else { throw BenchError("Stop or cleanup check failed.") }
}

private func micBenchmark(engine: PiperEngine, voice: TTSVoice) async throws {
    let preMicSnapshot = AudioDeviceMonitor.currentSnapshot()
    let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? AVAudioEngine() : nil
    let buffers = OSAllocatedUnfairLock(initialState: 0)
    if let mic {
        let source = mic.inputNode
        let inputFormat = source.outputFormat(forBus: 0)
        print(String(format: "Mic tap format: %.1f Hz, %d ch", inputFormat.sampleRate, inputFormat.channelCount))
        source.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in buffers.withLock { $0 += 1 } }
        try mic.start()
    } else {
        print("MIC CAPTURE SKIPPED: TCC microphone permission not authorized in this shell")
    }
    defer {
        mic?.stop()
        mic?.inputNode.removeTap(onBus: 0)
    }
    if mic != nil { try await Task.sleep(for: .milliseconds(250)) }
    let beforeCount = buffers.withLock { $0 }
    let before = AudioDeviceMonitor.currentSnapshot()
    if preMicSnapshot != before {
        print("Note: default device changed when mic tap started (\(preMicSnapshot.outputDeviceName) \(preMicSnapshot.outputSampleRate) Hz -> \(before.outputDeviceName) \(before.outputSampleRate) Hz)")
    }
    let during = OSAllocatedUnfairLock(initialState: Optional<AudioDeviceSnapshot>.none)
    let duringStartCount = OSAllocatedUnfairLock(initialState: 0)
    let audio = AudioPlaybackController()
    _ = try await synthesize("mic", text: shortText, engine: engine, voice: voice, speed: 1, audio: audio, playbackLimit: 8) {
        during.withLock { $0 = AudioDeviceMonitor.currentSnapshot() }
        duringStartCount.withLock { $0 = buffers.withLock { $0 } }
    }
    let playbackEndCount = buffers.withLock { $0 }
    let after = AudioDeviceMonitor.currentSnapshot()
    if mic != nil { try await Task.sleep(for: .milliseconds(250)) }
    let afterCount = buffers.withLock { $0 }
    guard before == during.withLock({ $0 }), before == after, !audio.isEngineRunning else {
        throw BenchError("Default audio devices or sample rates changed, or playback did not tear down.")
    }
    if mic != nil {
        let duringCount = playbackEndCount - duringStartCount.withLock { $0 }
        print("Microphone buffers before/during/after: \(beforeCount)/\(duringCount)/\(afterCount - playbackEndCount)")
        guard beforeCount > 0, duringCount > 0, afterCount > playbackEndCount else {
            throw BenchError("Authorized capture did not deliver buffers before, during, and after playback.")
        }
    }
    print("Coexistence passed: \(after.inputDeviceName) (\(after.inputSampleRate) Hz), "
          + "\(after.outputDeviceName) (\(after.outputSampleRate) Hz), playback engine idle")
}

let arguments = Set(CommandLine.arguments.dropFirst())
let modes: Set = ["--synthesize-bench", "--stop-bench", "--mic-coexistence"]
if arguments.contains("--help") {
    print("Usage: LocalTTSBench [--synthesize-bench] [--no-audio] [--stop-bench] [--mic-coexistence]")
} else {
    do {
        guard !arguments.isDisjoint(with: modes), arguments.isSubset(of: modes.union(["--no-audio"])) else {
            throw BenchError("Select a benchmark mode. Run LocalTTSBench --help for usage.")
        }
        let engine = PiperEngine()
        guard engine.descriptor.isAvailable, let voice = engine.availableVoices().first else {
            throw BenchError("Install Piper and at least one model before benchmarking.")
        }
        if arguments.contains("--synthesize-bench") {
            try await synthesisBenchmark(engine: engine, voice: voice, noAudio: arguments.contains("--no-audio"))
        }
        if arguments.contains("--stop-bench") { try await stopBenchmark(engine: engine, voice: voice) }
        if arguments.contains("--mic-coexistence") { try await micBenchmark(engine: engine, voice: voice) }
    } catch {
        FileHandle.standardError.write(Data(("Benchmark failed. \(error.localizedDescription)\n").utf8))
        exit(EXIT_FAILURE)
    }
}
