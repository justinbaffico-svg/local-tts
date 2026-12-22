import CoreFoundation
import Darwin
import Dispatch
import Foundation

public enum InboxCommand: Sendable, Equatable {
    case speak(text: String, speedOverride: Double?, voiceIDOverride: String?, interrupt: Bool?)
    case status(thinking: Bool)
}

public enum InboxChannelError: LocalizedError, Sendable, Equatable {
    case cannotCreateDirectory(String)
    case insecureDirectory(String)
    case cannotWatch(String, Int32)
    case cannotWrite(String)

    public var errorDescription: String? {
        switch self {
        case let .cannotCreateDirectory(path): return "The inbox folder could not be created at \(path)."
        case let .insecureDirectory(path): return "The inbox folder at \(path) must be a real owner-only folder (not a symlink or group/world-writable)."
        case let .cannotWatch(path, code): return "The inbox folder at \(path) could not be watched (error \(code))."
        case let .cannotWrite(detail): return "The command could not be written: \(detail)"
        }
    }

    public var recoverySuggestion: String? {
        "Choose a real inbox folder owned by you with private permissions (0700) in Settings, then turn background input on again."
    }
}

/// A deliberate, opt-in local inbox: a folder the user (or a script they run) drops small command files into.
///
/// There is no screen reading, no OCR, no Accessibility scraping, no clipboard polling, and no network port.
/// The folder is watched by the kernel (`kqueue` via `DispatchSource`), so there is no polling and zero idle CPU.
/// All directory listings, reads, unlinks, and moves are anchored to the validated directory descriptor.
public final class BackgroundInboxChannel: @unchecked Sendable {
    public static let maxFileBytes = 2 * 1024 * 1024

    private final class OwnedFD: @unchecked Sendable {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { close(fd) }
    }

    private struct Configuration: Sendable {
        let directoryFD: OwnedFD
        let autoDelete: Bool
        let onCommand: @Sendable (InboxCommand) -> Void
        let onError: (@Sendable (String) -> Void)?
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "LocalTTS.BackgroundInboxChannel", qos: .utility)
    private var source: DispatchSourceFileSystemObject?
    private var runID: UInt64 = 0
    private var running = false

    public init() {}

    deinit { stop() }

    public var isRunning: Bool {
        lock.withLock { running }
    }

    // MARK: Lifecycle

    public func start(
        directoryURL: URL,
        autoDelete: Bool = true,
        onError: (@Sendable (String) -> Void)? = nil,
        onCommand: @escaping @Sendable (InboxCommand) -> Void
    ) throws {
        stop()
        let dirFD = try Self.openValidatedPrivateDirectory(directoryURL)
        let dirOwned = OwnedFD(dirFD)

        let path = Self.cleanPath(directoryURL)
        let watchFD = open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard watchFD >= 0 else {
            let code = errno
            throw (code == ELOOP || code == ENOTDIR)
                ? InboxChannelError.insecureDirectory(path)
                : InboxChannelError.cannotWatch(path, code)
        }

        var dirStat = stat()
        var watchStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
              fstat(watchFD, &watchStat) == 0,
              dirStat.st_dev == watchStat.st_dev,
              dirStat.st_ino == watchStat.st_ino
        else {
            close(watchFD)
            throw InboxChannelError.insecureDirectory(path)
        }

        let watcher = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: watchFD, eventMask: .write, queue: queue)
        let id: UInt64 = lock.withLock {
            runID &+= 1
            running = true
            source = watcher
            return runID
        }
        let configuration = Configuration(
            directoryFD: dirOwned, autoDelete: autoDelete, onCommand: onCommand, onError: onError)
        watcher.setEventHandler { [weak self] in self?.drain(configuration, runID: id) }
        watcher.setCancelHandler { close(watchFD) }
        watcher.resume()
        queue.async { [weak self] in self?.drain(configuration, runID: id) }
    }

    public func stop() {
        let watcher: DispatchSourceFileSystemObject? = lock.withLock {
            guard running else { return nil }
            running = false
            runID &+= 1
            let current = source
            source = nil
            return current
        }
        watcher?.cancel()
    }

    private func isCurrent(_ id: UInt64) -> Bool {
        lock.withLock { running && runID == id }
    }

    // MARK: Draining (strictly descriptor-anchored)

    private func drain(_ configuration: Configuration, runID id: UInt64) {
        guard isCurrent(id) else { return }
        let names = Self.listRegularCandidates(inFD: configuration.directoryFD.fd)
        for name in names.sorted() {
            guard isCurrent(id) else { return }
            process(name, configuration, runID: id)
        }
    }

    private static func listRegularCandidates(inFD dirFD: Int32) -> [String] {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else { return [] }
        guard let stream = fdopendir(dupFD) else {
            close(dupFD)
            return []
        }
        defer { closedir(stream) }
        rewinddir(stream)

        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { continue }
            names.append(name)
        }
        return names
    }

    private func process(_ name: String, _ configuration: Configuration, runID id: UInt64) {
        let ext = (name as NSString).pathExtension.lowercased()
        guard ext == "txt" || ext == "json" else { return }
        let dirFD = configuration.directoryFD.fd

        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= off_t(Self.maxFileBytes)
        else { return }

        guard let data = Self.readBounded(fd: fd, maxBytes: Self.maxFileBytes) else { return }
        guard isCurrent(id) else { return }

        if configuration.autoDelete {
            guard unlinkat(dirFD, name, 0) == 0 else {
                let code = errno
                if code != ENOENT {
                    configuration.onError?("Could not delete processed inbox file \(name) (error \(code)).")
                }
                return
            }
        } else {
            guard Self.moveToProcessed(name, fromFD: dirFD, onError: configuration.onError) else {
                return
            }
        }

        let command = ext == "txt" ? Self.parseText(data) : Self.parseJSON(data)
        guard let command, isCurrent(id) else { return }
        configuration.onCommand(command)
    }

    private static func readBounded(fd: Int32, maxBytes: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(buffer, count: count)
            if data.count > maxBytes { return nil }
        }
        return data
    }

    private static func moveToProcessed(
        _ name: String,
        fromFD dirFD: Int32,
        onError: (@Sendable (String) -> Void)?
    ) -> Bool {
        do {
            let processedFD = try openValidatedProcessedSubdirectory(parentFD: dirFD)
            defer { close(processedFD) }

            var destinationName = name
            var check = stat()
            if fstatat(processedFD, destinationName, &check, AT_SYMLINK_NOFOLLOW) == 0 {
                destinationName = "\(UUID().uuidString)-\(name)"
            }
            guard renameat(dirFD, name, processedFD, destinationName) == 0 else {
                let code = errno
                onError?("Could not archive inbox command \(name) into processed/ (error \(code)). File was kept in the inbox.")
                return false
            }
            return true
        } catch {
            onError?("Could not archive inbox command \(name) into processed/: \(error.localizedDescription) File was kept in the inbox.")
            return false
        }
    }

    // MARK: Parsing

    static func parseText(_ data: Data) -> InboxCommand? {
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return nil }
        return .speak(text: text, speedOverride: nil, voiceIDOverride: nil, interrupt: nil)
    }

    static func parseJSON(_ data: Data) -> InboxCommand? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let type: String?
        if let rawType = object["type"] {
            guard let typeString = rawType as? String else { return nil }
            type = typeString.lowercased()
        } else {
            type = nil
        }

        switch type {
        case "status":
            switch (object["state"] as? String)?.lowercased() {
            case "thinking": return .status(thinking: true)
            case "idle", "clear": return .status(thinking: false)
            default: return nil
            }
        case "speak", nil:
            guard let raw = object["text"] as? String else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            var speed: Double?
            if let rawSpeed = object["speed"] {
                guard let number = rawSpeed as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite,
                      number.doubleValue > 0
                else { return nil }
                speed = min(max(number.doubleValue, 0.5), 2.0)
            }
            let voice = (object["voice"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let interrupt: Bool?
            if let rawInterrupt = object["interrupt"] {
                guard let number = rawInterrupt as? NSNumber,
                      CFGetTypeID(number) == CFBooleanGetTypeID()
                else { return nil }
                interrupt = number.boolValue
            } else {
                interrupt = nil
            }
            return .speak(text: text, speedOverride: speed, voiceIDOverride: voice, interrupt: interrupt)
        default:
            return nil
        }
    }

    // MARK: Writing

    /// Strictly increasing nanosecond wall-clock stamp per process so files written in sequence sort in order.
    private final class NameClock: @unchecked Sendable {
        static let shared = NameClock()
        private let lock = NSLock()
        private var last: UInt64 = 0
        func next() -> UInt64 {
            lock.withLock {
                let now = clock_gettime_nsec_np(CLOCK_REALTIME)
                last = max(now, last &+ 1)
                return last
            }
        }
    }

    /// Writes a command atomically anchored to the validated directory descriptor:
    /// `.tmp-<uuid>` first (0600, O_EXCL | O_NOFOLLOW), then `renameat()` to `<timestamp_ns>-<uuid>.json`.
    @discardableResult
    public static func writeCommand(_ command: InboxCommand, to directoryURL: URL) throws -> URL {
        var object: [String: Any]
        switch command {
        case let .speak(text, speed, voice, interrupt):
            object = ["type": "speak", "text": text]
            if let speed { object["speed"] = speed }
            if let voice { object["voice"] = voice }
            if let interrupt { object["interrupt"] = interrupt }
        case let .status(thinking):
            object = ["type": "status", "state": thinking ? "thinking" : "idle"]
        }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        } catch {
            throw InboxChannelError.cannotWrite(error.localizedDescription)
        }
        guard data.count <= maxFileBytes else {
            throw InboxChannelError.cannotWrite("Command exceeds the \(maxFileBytes)-byte inbox limit.")
        }

        let dirFD = try openValidatedPrivateDirectory(directoryURL)
        defer { close(dirFD) }

        let unique = UUID().uuidString
        let tempName = ".tmp-\(unique)"
        let stamp = String(format: "%020llu", NameClock.shared.next())
        let finalName = "\(stamp)-\(unique).json"

        let fd = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw InboxChannelError.cannotWrite("could not create \(tempName) (error \(errno))")
        }
        var closed = false
        defer { if !closed { close(fd) } }

        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw InboxChannelError.cannotWrite("write failed (error \(errno))")
                    }
                    offset += written
                }
            }
        } catch {
            close(fd)
            closed = true
            _ = unlinkat(dirFD, tempName, 0)
            throw error
        }
        close(fd)
        closed = true

        guard renameat(dirFD, tempName, dirFD, finalName) == 0 else {
            let code = errno
            _ = unlinkat(dirFD, tempName, 0)
            throw InboxChannelError.cannotWrite("rename failed (error \(code))")
        }
        return directoryURL.appendingPathComponent(finalName)
    }

    // MARK: Directory validation

    private static func cleanPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    private static func validateOwnerPrivateDirectory(fd: Int32, path: String) throws {
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw InboxChannelError.insecureDirectory(path)
        }
        guard st.st_uid == geteuid() else {
            throw InboxChannelError.insecureDirectory(path)
        }
        guard (st.st_mode & 0o022) == 0 else {
            throw InboxChannelError.insecureDirectory(path)
        }
        if (st.st_mode & 0o077) != 0 {
            guard fchmod(fd, 0o700) == 0, fstat(fd, &st) == 0, (st.st_mode & 0o077) == 0 else {
                throw InboxChannelError.insecureDirectory(path)
            }
        }
    }

    static func openValidatedPrivateDirectory(_ url: URL) throws -> Int32 {
        let path = cleanPath(url)
        var st = stat()
        if lstat(path, &st) != 0 {
            guard errno == ENOENT else {
                throw InboxChannelError.cannotCreateDirectory(path)
            }
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(
                    at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                throw InboxChannelError.cannotCreateDirectory(path)
            }
            if mkdir(path, 0o700) != 0 && errno != EEXIST {
                throw InboxChannelError.cannotCreateDirectory(path)
            }
        }

        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            throw (code == ELOOP || code == ENOTDIR)
                ? InboxChannelError.insecureDirectory(path)
                : InboxChannelError.cannotCreateDirectory(path)
        }
        do {
            try validateOwnerPrivateDirectory(fd: fd, path: path)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func openValidatedProcessedSubdirectory(parentFD: Int32) throws -> Int32 {
        if mkdirat(parentFD, "processed", 0o700) != 0 && errno != EEXIST {
            throw InboxChannelError.cannotCreateDirectory("processed/")
        }
        let fd = openat(parentFD, "processed", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            throw (code == ELOOP || code == ENOTDIR)
                ? InboxChannelError.insecureDirectory("processed/")
                : InboxChannelError.cannotCreateDirectory("processed/")
        }
        do {
            try validateOwnerPrivateDirectory(fd: fd, path: "processed/")
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
}
