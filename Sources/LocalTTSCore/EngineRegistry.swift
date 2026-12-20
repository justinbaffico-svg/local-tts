public struct EngineRegistry: Sendable {
    public let engines: [any TTSEngine]

    public init(engines: [any TTSEngine] = [PiperEngine(), KokoroEnginePlaceholder()]) {
        self.engines = engines
    }

    public func engine(withID id: String) -> (any TTSEngine)? {
        engines.first { $0.descriptor.id == id }
    }

    public var defaultAvailableEngine: (any TTSEngine)? {
        if let piper = engine(withID: "piper"), piper.descriptor.isAvailable { return piper }
        return engines.first { $0.descriptor.isAvailable }
    }
}
