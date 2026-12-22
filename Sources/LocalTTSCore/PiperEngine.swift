import CoreFoundation
import Darwin
import Foundation
import os

public final class PiperEngine: TTSEngine {
    private let executableOverride: URL?
    private let modelsOverride: [URL]?
    private let linkedModelURLsProvider: (@Sendable () -> [URL])?
    private let customModelsDirectoryProvider: (@Sendable () -> URL?)?
    private let includeDevWorkspaceFallback: Bool
    private let includeLinkedModelsWhenOverridden: Bool
    private let activeRuns = OSAllocatedUnfairLock(initialState: [PiperRun]())

    public init(
        piperExecutableURL: URL? = nil, modelsDirectories: [URL]? = nil,
        linkedModelURLsProvider: (@Sendable () -> [URL])? = nil,
        customModelsDirectoryProvider: (@Sendable () -> URL?)? = nil,
        includeDevWorkspaceFallback: Bool = true,
        includeLinkedModelsWhenOverridden: Bool = false
    ) {
        executableOverride = piperExecutableURL
        modelsOverride = modelsDirectories
        self.linkedModelURLsProvider = linkedModelURLsProvider
        self.customModelsDirectoryProvider = customModelsDirectoryProvider
        self.includeDevWorkspaceFallback = includeDevWorkspaceFallback
        self.includeLinkedModelsWhenOverridden = includeLinkedModelsWhenOverridden
    }

    public var descriptor: TTSEngineDescriptor {
        let installed = resolveExecutableURL() != nil
        return TTSEngineDescriptor(id: "piper", displayName: "Piper", licenseSummary: "GPL-3.0 (runner)",
                                   isAvailable: installed,
                                   statusNote: installed ? "Ready for offline synthesis." : "Piper executable not found.")
    }

    public func resolveExecutableURL() -> URL? {
        let candidates = executableOverride.map { [$0] }
            ?? ([Self.environmentURL("LOCAL_TTS_PIPER_BIN")].compactMap { $0 }
                + Self.workspaceCandidates(".venv/bin/piper-tts")
                + [Self.supportDirectory.appendingPathComponent("venv/bin/piper-tts"),
                   URL(fileURLWithPath: "/opt/homebrew/bin/piper-tts"),
                   URL(fileURLWithPath: "/usr/local/bin/piper-tts")])
        return candidates.first { candidate in
            var isDirectory: ObjCBool = false
            let files = FileManager.default
            return files.fileExists(atPath: candidate.path, isDirectory: &isDirectory)
                && !isDirectory.boolValue && files.isExecutableFile(atPath: candidate.path)
        }
    }

    public static func defaultManagedModelsDirectory() -> URL {
        supportDirectory.appendingPathComponent("models/piper", isDirectory: true)
    }

    public func primaryWritableModelsDirectory() -> URL {
        Self.environmentURL("LOCAL_TTS_MODELS_DIR")
            ?? customModelsDirectoryProvider?() ?? Self.defaultManagedModelsDirectory()
    }

    public static func validateVoiceConfig(at configURL: URL) throws -> (sampleRate: Double, phonemeType: String) {
        do {
            let data = try LocalModelImporter.readBoundedRegularFile(
                at: configURL, maxBytes: LocalModelImporter.maxConfigBytes, allowSymlink: true
            )
            return try LocalModelImporter.validateConfigData(data)
        } catch let error as ModelImportError {
            throw TTSEngineError.engineUnavailable("\(configURL.lastPathComponent): \(error.localizedDescription)")
        }
    }

    public func availableVoices() -> [TTSVoice] {
        var candidates: [(url: URL, isLinked: Bool)] = modelDirectories().flatMap { directory -> [(URL, Bool)] in
            guard LocalModelImporter.isRealDirectoryNoFollow(directory),
                  !LocalModelImporter.isInsideAppBundle(directory) else { return [] }
            let items = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )) ?? []
            return items.map { ($0, false) }
        }
        if modelsOverride == nil || includeLinkedModelsWhenOverridden {
            candidates += (linkedModelURLsProvider?() ?? []).map { ($0, true) }
        }
        var voices: [String: TTSVoice] = [:]
        for (model, isLinked) in candidates where model.isFileURL && model.pathExtension == "onnx" {
            let id = model.deletingPathExtension().lastPathComponent
            let config = model.appendingPathExtension("json")
            let modelIsValidFile = isLinked
                ? (!LocalModelImporter.isInsideAppBundle(model) && LocalModelImporter.isRegularFileFollowingSymlink(model))
                : LocalModelImporter.isRegularFileNoFollow(model)
            guard voices[id] == nil, modelIsValidFile,
                  let configData = try? LocalModelImporter.readBoundedRegularFile(
                      at: config, maxBytes: LocalModelImporter.maxConfigBytes, allowSymlink: isLinked
                  ),
                  let metadata = try? JSONSerialization.jsonObject(with: configData) as? [String: Any],
                  let validated = try? LocalModelImporter.validateConfigData(configData) else { continue }
            let espeak = metadata["espeak"] as? [String: Any]
            let language = metadata["language"] as? [String: Any]
            let parts = id.split(separator: "-")
            let name = parts.dropFirst().dropLast().joined(separator: " ")
            let dataset = metadata["dataset"] as? String ?? name
            let friendlyName = [dataset.lowercased(), name.lowercased()].contains("ljspeech")
                ? "LJ Speech" : (name.isEmpty ? (dataset.isEmpty ? id : dataset) : name).capitalized
            let quality = parts.count >= 3 ? String(parts.last ?? "") : ""
            voices[id] = TTSVoice(
                id: id, displayName: quality.isEmpty ? friendlyName : "\(friendlyName) (\(quality.capitalized))",
                engineID: "piper", language: language?["code"] as? String ?? espeak?["voice"] as? String ?? String(parts.first ?? ""),
                quality: quality, sampleRate: validated.sampleRate,
                modelPath: model, configPath: config, licenseSummary: Self.license(for: model, dataset: dataset, name: name)
            )
        }
        return voices.values.sorted {
            let preferred = "en_US-ljspeech-medium"
            if $0.id == preferred { return $1.id != preferred }
            if $1.id == preferred { return false }
            return $0.id < $1.id
        }
    }

    private static func license(for model: URL, dataset: String, name: String) -> String {
        let card = model.deletingPathExtension().appendingPathExtension("MODEL_CARD.md")
        if let cardData = try? LocalModelImporter.readBoundedRegularFile(
            at: card, maxBytes: LocalModelImporter.maxModelCardBytes, allowSymlink: true
        ), let contents = String(data: cardData, encoding: .utf8) {
            for line in contents.split(whereSeparator: \.isNewline) {
                let entry = line.trimmingCharacters(in: CharacterSet(charactersIn: " *-\t"))
                if entry.lowercased().hasPrefix("license:") {
                    let value = entry.dropFirst("license:".count).trimmingCharacters(in: CharacterSet(charactersIn: " *\t"))
                    if !value.isEmpty { return value }
                }
            }
        }
        let identifiers = [dataset.lowercased(), name.lowercased()]
        if identifiers.contains("ljspeech") { return "Public Domain (LJ Speech)" }
        if identifiers.contains("joe") { return "CC0 (OHF Voice Datasets)" }
        return "Check MODEL_CARD"
    }

    private func modelDirectories() -> [URL] {
        if let modelsOverride {
            return modelsOverride.filter { !LocalModelImporter.isInsideAppBundle($0) }
        }
        if ProcessInfo.processInfo.environment["LOCAL_TTS_EXCLUSIVE_MODELS_DIR"] == "1",
           let envDir = Self.environmentURL("LOCAL_TTS_MODELS_DIR") {
            return LocalModelImporter.isInsideAppBundle(envDir) ? [] : [envDir]
        }
        var directories = [Self.environmentURL("LOCAL_TTS_MODELS_DIR"), customModelsDirectoryProvider?(),
                           Self.defaultManagedModelsDirectory()].compactMap { $0 }
        if includeDevWorkspaceFallback, ProcessInfo.processInfo.environment["LOCAL_TTS_NO_WORKSPACE_MODELS"] != "1" {
            let resources = Bundle.main.resourceURL?.resolvingSymlinksInPath().path
            directories += Self.workspaceCandidates("models/piper").filter { candidate in
                guard let resources else { return true }
                let path = candidate.resolvingSymlinksInPath().path
                return path != resources && !path.hasPrefix(resources + "/")
            }
        }
        var seen = Set<URL>()
        return directories.filter {
            !LocalModelImporter.isInsideAppBundle($0) && seen.insert($0.standardizedFileURL).inserted
        }
    }

    private static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LocalTTS", isDirectory: true)
    }

    private static func environmentURL(_ key: String) -> URL? {
        guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else { return nil }
        return URL(fileURLWithPath: NSString(string: value).expandingTildeInPath)
    }

    private static func workspaceCandidates(_ workspacePath: String) -> [URL] {
        var urls: [URL] = []
        if let value = Bundle.main.object(forInfoDictionaryKey: "LocalTTSWorkspacePath") as? String, !value.isEmpty {
            urls.append(URL(fileURLWithPath: value, isDirectory: true).appendingPathComponent(workspacePath))
        }
        for start in [Bundle.main.bundleURL, URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)] {
            var directory = start
            for _ in 0...4 {
                urls.append(directory.appendingPathComponent(workspacePath))
                let parent = directory.deletingLastPathComponent()
                if parent == directory { break }
                directory = parent
            }
        }
        return urls
    }

    public static func lengthScale(forSpeed speed: Double) -> Double {
        1 / SynthesisRequest.clampSpeed(speed)
    }

    public static func normalizeText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n(?:[^\\S\n]*\n){2,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func synthesizeStream(_ request: SynthesisRequest) -> AsyncThrowingStream<TTSAudioChunk, Error> {
        synthesizeStream(request, onProcessStarted: nil)
    }

    public func synthesizeStream(
        _ request: SynthesisRequest, onProcessStarted: (@Sendable (Int32) -> Void)?
    ) -> AsyncThrowingStream<TTSAudioChunk, Error> {
        AsyncThrowingStream { continuation in
            guard let executable = resolveExecutableURL() else {
                continuation.finish(throwing: TTSEngineError.engineUnavailable(descriptor.statusNote))
                return
            }
            guard FileManager.default.fileExists(atPath: request.voice.modelPath.path),
                  FileManager.default.fileExists(atPath: request.voice.configPath.path) else {
                continuation.finish(throwing: TTSEngineError.voiceNotFound(request.voice.id))
                return
            }
            let text = Self.normalizeText(request.text)
            guard !text.isEmpty else {
                continuation.finish(throwing: TTSEngineError.emptyInput)
                return
            }
            let sampleRate: Double
            do {
                sampleRate = try Self.validateVoiceConfig(at: request.voice.configPath).sampleRate
            } catch {
                continuation.finish(throwing: error)
                return
            }

            let run = PiperRun()
            activeRuns.withLock { $0.append(run) }
            continuation.onTermination = { @Sendable termination in
                if case .cancelled = termination { run.cancel() }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    run.finished.leave()
                    self.activeRuns.withLock { $0.removeAll { $0 === run } }
                }
                run.synthesize(request, text: text, sampleRate: sampleRate, executable: executable,
                               onProcessStarted: onProcessStarted, continuation: continuation)
            }
        }
    }

    func stopAndReapActiveRuns() {
        let runs = activeRuns.withLock { $0 }
        for run in runs { run.cancel() }
        let deadline = DispatchTime.now() + .seconds(1)
        for run in runs { _ = run.finished.wait(timeout: deadline) }
    }
}

private final class PiperRun: Sendable {
    private struct State {
        var process: Process?
        var pid: Int32?
        var cancelled = false
        var exited = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    let finished = DispatchGroup()

    init() { finished.enter() }

    func cancel() {
        let pid = state.withLock { state -> Int32? in
            guard !state.cancelled else { return nil }
            state.cancelled = true
            guard !state.exited, let process = state.process, process.isRunning else { return nil }
            process.terminate()
            return state.pid
        }
        guard let pid else { return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(200)) { [self] in
            state.withLock { state in
                if !state.exited, state.pid == pid, state.process?.isRunning == true {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    func synthesize(
        _ request: SynthesisRequest, text: String, sampleRate: Double, executable: URL,
        onProcessStarted: (@Sendable (Int32) -> Void)?,
        continuation: AsyncThrowingStream<TTSAudioChunk, Error>.Continuation
    ) {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = executable
        let locale = Locale(identifier: "en_US_POSIX")
        process.arguments = [
            "--model", request.voice.modelPath.path, "--config", request.voice.configPath.path,
            "--length-scale", String(format: "%.4f", locale: locale, PiperEngine.lengthScale(forSpeed: request.speed)),
            "--sentence-silence", String(format: "%.2f", locale: locale, request.sentenceSilence), "--output-raw",
        ]
        var environment = ProcessInfo.processInfo.environment.filter { ["PATH", "HOME", "TMPDIR", "LANG"].contains($0.key) }
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HUB_OFFLINE"] = "1"
        environment["OMP_NUM_THREADS"] = "4"
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            let pid = try state.withLock { state in
                guard !state.cancelled else { throw TTSEngineError.cancelled }
                do { try process.run() }
                catch { throw TTSEngineError.processLaunchFailed(error.localizedDescription) }
                state.process = process
                state.pid = process.processIdentifier
                return process.processIdentifier
            }
            let input = stdin.fileHandleForWriting
            _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
            let workers = DispatchGroup()
            DispatchQueue.global(qos: .userInitiated).async(group: workers) {
                defer { try? input.close() }
                try? input.write(contentsOf: Data((text + "\n").utf8))
            }
            let diagnostics = OSAllocatedUnfairLock(initialState: Data())
            DispatchQueue.global(qos: .utility).async(group: workers) {
                let handle = stderr.fileHandleForReading
                defer { try? handle.close() }
                while let bytes = try? handle.read(upToCount: 8192), !bytes.isEmpty {
                    diagnostics.withLock { $0.append(bytes.prefix(max(0, 16_384 - $0.count))) }
                }
            }
            onProcessStarted?(pid)
            let format = AudioStreamFormat(sampleRate: sampleRate, channels: 1)
            let output = stdout.fileHandleForReading
            var buffered = Data()
            var targetSize = 2048
            var readError: (any Error)?
            do {
                while let bytes = try output.read(upToCount: targetSize), !bytes.isEmpty {
                    buffered.append(bytes)
                    guard buffered.count >= targetSize else { continue }
                    let wholeBytes = buffered.count & ~1
                    continuation.yield(TTSAudioChunk(pcmData: Data(buffered.prefix(wholeBytes)), format: format, isFinal: false))
                    buffered = Data(buffered.dropFirst(wholeBytes))
                    targetSize = 8192
                }
            } catch {
                readError = error
                cancel()
            }
            try? output.close()
            process.waitUntilExit()
            let cancelled = state.withLock { state in
                state.exited = true
                state.process = nil
                return state.cancelled
            }
            workers.wait()
            if let readError { throw readError }
            if cancelled { throw TTSEngineError.cancelled }
            if process.terminationStatus != 0 {
                let message = diagnostics.withLock { String(decoding: $0, as: UTF8.self) }
                throw TTSEngineError.synthesisFailed(exitCode: process.terminationStatus,
                                                     stderr: message.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let tail = Data(buffered.prefix(buffered.count & ~1))
            continuation.yield(TTSAudioChunk(pcmData: tail, format: format, isFinal: true))
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
}
