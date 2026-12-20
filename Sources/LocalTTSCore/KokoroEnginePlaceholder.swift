public struct KokoroEnginePlaceholder: TTSEngine {
    public init() {}

    public let descriptor = TTSEngineDescriptor(
        id: "kokoro",
        displayName: "Kokoro (Future — Not Installed)",
        licenseSummary: "Apache-2.0 (model); check G2P license",
        isAvailable: false,
        statusNote: "Replaceable TTSEngine slot ready for future Kokoro MLX/ONNX runner."
    )

    public func availableVoices() -> [TTSVoice] { [] }

    public func synthesizeStream(_ request: SynthesisRequest) -> AsyncThrowingStream<TTSAudioChunk, Error> {
        AsyncThrowingStream { $0.finish(throwing: TTSEngineError.engineUnavailable(descriptor.statusNote)) }
    }
}
