import Foundation

/// End the preview synchronously. Only the full recording's result can reach
/// the insertion callback, even when a cancelled draft returns successfully.
@MainActor
public enum FinalTranscription {
    @discardableResult
    public static func start(
        preview: LivePreviewScheduler?, samples: [Int16],
        client: WhisperClient, language: WhisperLanguage,
        trace: HoldTrace? = nil,
        echo: EchoReferenceInput? = nil,
        encode: @escaping @Sendable ([Int16]) throws -> Data = { try WavEncoder.encode(samples: $0) },
        status: @escaping (AppStatus) -> Void,
        insert: @escaping (String) -> Void,
        failure: @escaping (Error) -> Void
    ) -> Task<Void, Never> {
        preview?.stop()
        status(.transcribing)
        return Task {
            do {
                let upload = await echo?.upload(micCount: samples.count)
                if let upload { trace?.echoReference(upload.label) }
                let (wav, stereo, gainDb) = try await Task.detached(priority: .userInitiated) {
                    let audio = LevelNormalizer.whisper.normalize(samples)
                    // Channel 0 is exactly the mono request; the reference is never normalized.
                    let stereo = try upload?.reference.map { try WavEncoder.encode(channels: [audio.samples, $0]) }
                    return (try encode(audio.samples), stereo, audio.gainDb)
                }.value
                trace?.appliedGain(gainDb)
                var warming = false
                // Keep the existing bounded warm-up gate. If it expires, the
                // final attempt still has the normal 500/503 retry budget.
                trace?.beginGate()
                let ready = await client.waitUntilReady {
                    warming = true
                    status(.warmingUp)
                }
                guard !Task.isCancelled else { return }
                trace?.endGate(waited: warming || !ready)
                if warming { status(.transcribing) }
                let result = try await client.transcribe(wavData: wav, echoReference: stereo, language: language,
                                                        trace: trace)
                guard !Task.isCancelled else { return }
                trace?.completed()
                insert(result.text)
            } catch {
                trace?.completed(error: error)
                failure(error)
            }
        }
    }
}
