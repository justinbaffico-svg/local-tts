import Foundation
import LocalTTSCore

private struct CLIError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func printUsage() {
    print("""
    Usage:
      local-tts-cli speak <text> [--speed <0.5..2.0>] [--voice <id>] [--queue | --interrupt] [--inbox <dir>]
      local-tts-cli speak --stdin [--speed <0.5..2.0>] [--voice <id>] [--queue | --interrupt] [--inbox <dir>]
      local-tts-cli status <thinking|idle|clear> [--inbox <dir>]
      local-tts-cli info [--inbox <dir>]
      local-tts-cli --help

    Writes atomic deliberate commands into LocalTTS's opt-in local inbox folder.
    Does not monitor the screen, run OCR, open network ports, or change system settings.
    """)
}

private func appDefaults() -> UserDefaults {
    UserDefaults(suiteName: "com.localtts.app") ?? .standard
}

private func configuredInboxURL(override: String?) -> URL {
    if let override, !override.isEmpty {
        return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
    }
    if let saved = appDefaults().string(forKey: "LocalTTS.settings.backgroundInboxPath"), !saved.isEmpty {
        return URL(fileURLWithPath: (saved as NSString).expandingTildeInPath, isDirectory: true)
    }
    return AppSettings.defaultInboxDirectory
}

private func readBoundedStdin(maxBytes: Int) throws -> Data {
    let handle = FileHandle.standardInput
    var data = Data()
    while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
        data.append(chunk)
        if data.count > maxBytes {
            throw CLIError("Input exceeds the \(maxBytes)-byte inbox limit.")
        }
    }
    return data
}

private func run() throws {
    var args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else {
        printUsage()
        throw CLIError("Missing command.")
    }
    args.removeFirst()

    if command == "--help" || command == "-h" || command == "help" {
        printUsage()
        return
    }

    var inboxOverride: String?
    var speedOverride: Double?
    var voiceOverride: String?
    var interrupt: Bool?
    var readStdin = false
    var positional: [String] = []

    var index = 0
    while index < args.count {
        let arg = args[index]
        switch arg {
        case "--inbox":
            index += 1
            guard index < args.count else { throw CLIError("Missing path after --inbox.") }
            inboxOverride = args[index]
        case "--speed":
            index += 1
            guard index < args.count, let value = Double(args[index]), value.isFinite else {
                throw CLIError("Invalid numeric value after --speed.")
            }
            speedOverride = SynthesisRequest.clampSpeed(value)
        case "--voice":
            index += 1
            guard index < args.count, !args[index].isEmpty else { throw CLIError("Missing voice ID after --voice.") }
            voiceOverride = args[index]
        case "--queue":
            interrupt = false
        case "--interrupt":
            interrupt = true
        case "--stdin":
            readStdin = true
        case "--help", "-h":
            printUsage()
            return
        default:
            positional.append(arg)
        }
        index += 1
    }

    let inboxURL = configuredInboxURL(override: inboxOverride)

    switch command {
    case "info":
        let defaults = appDefaults()
        let enabled = defaults.object(forKey: "LocalTTS.settings.backgroundInputEnabled") as? Bool ?? false
        let customModels = defaults.string(forKey: "LocalTTS.settings.customModelsDirectory")
        let modelsURL = (customModels?.isEmpty == false)
            ? URL(fileURLWithPath: (customModels! as NSString).expandingTildeInPath, isDirectory: true)
            : AppSettings.defaultManagedModelsDirectory
        print("inbox_path: \(inboxURL.path)")
        print("background_input_enabled: \(enabled)")
        print("managed_models_path: \(modelsURL.path)")
        print("inbox_exists: \(FileManager.default.fileExists(atPath: inboxURL.path))")

    case "status":
        guard let rawState = positional.first?.lowercased(), positional.count == 1 else {
            throw CLIError("Expected exactly one status value: thinking, idle, or clear.")
        }
        let thinking: Bool
        switch rawState {
        case "thinking": thinking = true
        case "idle", "clear": thinking = false
        default: throw CLIError("Unknown status '\(rawState)'. Use thinking, idle, or clear.")
        }
        let written = try BackgroundInboxChannel.writeCommand(.status(thinking: thinking), to: inboxURL)
        print("Queued status '\(rawState)' -> \(written.lastPathComponent)")

    case "speak":
        let text: String
        if readStdin {
            let data = try readBoundedStdin(maxBytes: BackgroundInboxChannel.maxFileBytes)
            text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            text = positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { throw CLIError("Provide text to speak or pass --stdin.") }
        guard text.utf8.count <= BackgroundInboxChannel.maxFileBytes else {
            throw CLIError("Input exceeds the \(BackgroundInboxChannel.maxFileBytes)-byte inbox limit.")
        }
        let written = try BackgroundInboxChannel.writeCommand(
            .speak(text: text, speedOverride: speedOverride, voiceIDOverride: voiceOverride, interrupt: interrupt),
            to: inboxURL
        )
        print("Queued speech (\(text.count) chars) -> \(written.lastPathComponent)")

    default:
        printUsage()
        throw CLIError("Unknown command '\(command)'.")
    }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data(("local-tts-cli: \(error.localizedDescription)\n").utf8))
    exit(EXIT_FAILURE)
}
