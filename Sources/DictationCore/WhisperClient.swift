import Foundation
import os

/// Builds the HTTP requests for the whisper contract. Split out from the
/// networking so request shaping (URL, method, headers, content-type, body)
/// can be unit-tested without hitting the network.
public enum WhisperRequestFactory {

    /// `GET /health`
    public static func healthRequest(baseURL: URL) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("health"))
        request.httpMethod = "GET"
        return request
    }

    /// `POST /start` - wakes the server and loads the model.
    public static func startRequest(baseURL: URL) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("start"))
        request.httpMethod = "POST"
        return request
    }

    /// The header that marks channel 1 as the Mac's own output.
    public static let echoReferenceHeader = "X-Echo-Reference"
    public static let echoReferenceValue = "system-output"

    /// `POST /transcribe` with `Content-Type: audio/wav`, `X-Language` header,
    /// and the WAV bytes as the body. A body with an echo reference adds
    /// `X-Echo-Reference: system-output`.
    public static func transcribeRequest(
        baseURL: URL,
        body: TranscribeBody,
        language: WhisperLanguage
    ) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("transcribe"))
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.setValue(language.rawValue, forHTTPHeaderField: "X-Language")
        if body.channels > 1 { request.setValue(echoReferenceValue, forHTTPHeaderField: echoReferenceHeader) }
        // The wire format is canonical 16 kHz Int16. Allow 0.25 s per audio
        // second plus 10 s for a pending 30 s preview and transport.
        let bytesPerSecond = Int(WavEncoder.defaultSampleRate) * MemoryLayout<Int16>.size * body.channels
        let seconds = Double(max(0, body.wav.count - 44)) / Double(bytesPerSecond)
        request.timeoutInterval = max(30, 0.25 * seconds + 10)
        request.httpBody = body.wav
        return request
    }

    /// `GET /dictionary`
    public static func dictionaryGetRequest(baseURL: URL) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("dictionary"))
        request.httpMethod = "GET"
        return request
    }

    /// `PUT /dictionary` with JSON body `{"words":[...],"replacements":{...}}`.
    public static func dictionaryPutRequest(
        baseURL: URL,
        dictionary: WhisperDictionary
    ) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("dictionary"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        request.httpBody = try encoder.encode(dictionary)
        return request
    }
}

/// The final request's audio: the microphone alone, or with the echo reference as a
/// second channel. The mono WAV always travels along, so an old server never costs the
/// dictation.
public enum TranscribeBody: Equatable, Sendable {
    case mono(Data)
    case withEchoReference(stereo: Data, mono: Data)

    public var wav: Data {
        switch self {
        case .mono(let wav), .withEchoReference(let wav, _): return wav
        }
    }

    public var channels: Int {
        switch self {
        case .mono: return 1
        case .withEchoReference: return 2
        }
    }

    /// What a reply told us about the body.
    public enum Reply: Equatable, Sendable {
        case status(Int)
        /// A decoded 200; `echo` is whether it carried the `echo` report.
        case decoded(echo: Bool)
    }

    /// An old server either rejects the second channel (400) or averages both channels
    /// and answers without `echo`, which transcribes the music. Either way the mono body
    /// goes out once more; a mono body never falls back again.
    public func fallback(after reply: Reply) -> Self? {
        switch (self, reply) {
        case (.withEchoReference(_, let mono), .status(400)), (.withEchoReference(_, let mono), .decoded(echo: false)):
            return .mono(mono)
        case (.withEchoReference, _), (.mono, _): return nil
        }
    }

    /// Hold-log `echo_reference` after the fallback.
    public static let serverUnsupportedLabel = "server_unsupported"
}

/// Async client for the whisper server.
///
/// Handles the documented failure modes without ever trapping: 502 backend
/// down, empty text, network/timeout, and the not-yet-ready-after-`/start` race
/// (gated by `waitUntilReady` and ridden out by a bounded retry loop in
/// `transcribe`). TLS certificates get the system's normal validation.
public final class WhisperClient: Sendable {

    public let baseURL: URL
    private let session: URLSession
    private let ownsSession: Bool
    private static let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "Whisper")

    /// - Parameters:
    ///   - baseURL: Server base, e.g. `http://127.0.0.1:9876`.
    ///   - session: Inject a custom session for tests; defaults to an ephemeral
    ///     session with a 30 s default, overridden for long transcriptions.
    public init(baseURL: URL, session: URLSession? = nil) {
        self.baseURL = baseURL
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    /// `GET /health`
    public func health() async throws -> HealthResponse {
        let request = WhisperRequestFactory.healthRequest(baseURL: baseURL)
        let (data, response) = try await perform(request)
        try ensureOK(response)
        return try decode(HealthResponse.self, from: data)
    }

    /// `POST /start` - fire on hotkey-down so the model warms while the user is
    /// still speaking.
    @discardableResult
    public func start() async throws -> HealthResponse {
        let request = WhisperRequestFactory.startRequest(baseURL: baseURL)
        let (data, response) = try await perform(request)
        try ensureOK(response)
        return try decode(HealthResponse.self, from: data)
    }

    /// `GET /dictionary`
    public func fetchDictionary() async throws -> WhisperDictionary {
        let request = WhisperRequestFactory.dictionaryGetRequest(baseURL: baseURL)
        let (data, response) = try await perform(request)
        try ensureOK(response)
        return try decode(WhisperDictionary.self, from: data)
    }

    /// `PUT /dictionary`
    public func saveDictionary(_ dictionary: WhisperDictionary) async throws -> WhisperDictionary {
        let request: URLRequest
        do {
            request = try WhisperRequestFactory.dictionaryPutRequest(
                baseURL: baseURL,
                dictionary: dictionary
            )
        } catch {
            throw WhisperError.decoding
        }
        let (data, response) = try await perform(request)
        try ensureOK(response)
        return try decode(WhisperDictionary.self, from: data)
    }

    /// How long `waitUntilReady` polls before giving up, and how often it polls.
    /// The model typically loads within a few seconds of `/start`.
    public static let defaultReadyTimeout: TimeInterval = 15
    public static let defaultReadyPollInterval: TimeInterval = 0.4

    /// One `GET /health`, reduced to a simple readiness bool. Never throws -
    /// any transport/decoding hiccup is reported as "not ready".
    public func isReadyNow() async -> Bool {
        (try? await health())?.isReady ?? false
    }

    /// Polls `GET /health` until the model reports ready or `timeout` elapses,
    /// returning the final readiness. The server boots asleep and loads the
    /// model a few seconds after `/start`; sending audio before then makes it
    /// 500, so callers use this to gate `/transcribe`. Transient errors while
    /// polling are treated as "not ready yet" and retried until the deadline.
    @discardableResult
    public func waitUntilReady(
        timeout: TimeInterval = WhisperClient.defaultReadyTimeout,
        pollInterval: TimeInterval = WhisperClient.defaultReadyPollInterval,
        onWaiting: @escaping @MainActor @Sendable () -> Void = {}
    ) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeout)
        // A request timeout alone is an inactivity limit. Race the whole loop
        // against the same deadline so even a stalled first probe is cancelled.
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await Self.pollReady(until: deadline, pollInterval: pollInterval, onWaiting: onWaiting) {
                    await self.isReadyNow()
                }
            }
            group.addTask {
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return false } // The poll finished first.
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }

    static func pollReady(
        until deadline: ContinuousClock.Instant, pollInterval: TimeInterval,
        now: () -> ContinuousClock.Instant = { .now },
        onWaiting: @MainActor () -> Void = {},
        probe: () async -> Bool
    ) async -> Bool {
        var first = true
        while !Task.isCancelled, now() < deadline {
            let ready = await probe()
            guard !Task.isCancelled, now() < deadline else { return false }
            if ready { return true }
            if first {
                await onWaiting()
                first = false
            }
            do { try await Task.sleep(for: .seconds(pollInterval)) }
            catch { return false } // Cancelled by the deadline or caller.
        }
        return false
    }

    /// One Whisper window. Copy just the suffix under the capture lock so the
    /// next audio tap never has to copy the entire recording on mutation.
    private static let previewWindowSamples = 30 * Int(WavEncoder.defaultSampleRate)

    public static func previewSnapshot(_ samples: [Int16]) -> [Int16] {
        samples.withUnsafeBufferPointer { Array($0.suffix(previewWindowSamples)) }
    }

    /// Best effort only. Check readiness for each snapshot, then reuse the
    /// final path's format and silence filter, but never its retry budget.
    public func preview(samples: [Int16], language: WhisperLanguage, trace: HoldTrace? = nil) async -> String? {
        guard !Task.isCancelled, await isReadyNow(), !Task.isCancelled else { return nil }
        let window = samples.count > Self.previewWindowSamples ? Self.previewSnapshot(samples) : samples
        let audio = LevelNormalizer.whisper.normalize(window)
        guard let wav = try? WavEncoder.encode(samples: audio.samples), !Task.isCancelled else { return nil }
        let sent = await trace?.previewSent()
        guard !Task.isCancelled else { return nil }
        let result = try? await transcribeOnce(.mono(wav), language: language)
        if let sent { await trace?.previewFinished(since: sent) }
        return result?.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `POST /transcribe`. Retries a bounded number of times on a not-ready
    /// backend (HTTP 500/503) with exponential backoff, since even just after a
    /// "ready" health the very first transcribe can race the model swap-in.
    /// With `echoReference` (stereo: microphone, system output) an old server gets
    /// the mono `wavData` once more instead.
    public func transcribe(
        wavData: Data,
        echoReference: Data? = nil,
        language: WhisperLanguage,
        trace: HoldTrace? = nil
    ) async throws -> TranscribeResponse {
        var body = echoReference.map { TranscribeBody.withEchoReference(stereo: $0, mono: wavData) } ?? .mono(wavData)
        // One initial attempt plus one retry per delay. A draft calls
        // transcribeOnce directly and never consumes this budget.
        var delays = [UInt64(500_000_000), 1_000_000_000, 2_000_000_000].makeIterator()
        while true {
            do {
                await trace?.attempt(bytes: body.wav.count)
                return try await transcribeOnce(body, language: language, trace: trace)
            } catch WhisperError.notReady {
                guard let backoff = delays.next() else { throw WhisperError.notReady }
                try? await Task.sleep(nanoseconds: backoff)
            } catch let unsupported as EchoReferenceUnsupported {
                Self.log.notice("Server ignores X-Echo-Reference (\(unsupported.reply, privacy: .public)); resending mono")
                await trace?.echoReference(TranscribeBody.serverUnsupportedLabel)
                body = unsupported.mono
            }
        }
    }

    /// Control flow inside `transcribe` only: the server can't use the reference.
    private struct EchoReferenceUnsupported: Error {
        let mono: TranscribeBody
        let reply: String
    }

    private func transcribeOnce(
        _ body: TranscribeBody,
        language: WhisperLanguage,
        trace: HoldTrace? = nil
    ) async throws -> TranscribeResponse {
        let request = WhisperRequestFactory.transcribeRequest(baseURL: baseURL, body: body, language: language)
        let (data, response) = try await perform(request)

        guard let http = response as? HTTPURLResponse else {
            throw WhisperError.decoding
        }
        await trace?.received(status: http.statusCode)
        if let mono = body.fallback(after: .status(http.statusCode)) {
            throw EchoReferenceUnsupported(mono: mono, reply: "HTTP \(http.statusCode)")
        }
        try Endpoint.transcription.check(http.statusCode)

        let decoded = try decode(TranscribeResponse.self, from: data)
        if let mono = body.fallback(after: .decoded(echo: decoded.echo != nil)) {
            throw EchoReferenceUnsupported(mono: mono, reply: "no echo report")
        }
        // Silence does not come back empty. Whisper answers it with subtitle
        // boilerplate ("Untertitelung des ZDF, 2020"), which the server reports
        // as an ordinary success - so treat it as the no-speech case it is,
        // rather than pasting it into the user's document.
        let pattern = SilenceArtifactFilter.matchingPattern(decoded.text)
        await trace?.decoded(decoded, pattern: pattern)
        if pattern != nil { throw WhisperError.emptyText }
        return decoded
    }

    // MARK: - Helpers

    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch let error as WhisperError {
            throw error
        } catch {
            throw WhisperError.unreachable(error.localizedDescription)
        }
    }

    private func ensureOK(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw WhisperError.decoding
        }
        try Endpoint.standard.check(http.statusCode)
    }

    private enum Endpoint {
        case standard, transcription

        // Only /transcribe races model loading. A 502 always means backend down.
        func check(_ status: Int) throws {
            switch (self, status) {
            case (_, 200..<300): return
            case (_, 502): throw WhisperError.backendDown
            case (.transcription, 500), (.transcription, 503): throw WhisperError.notReady
            default: throw WhisperError.httpStatus(status)
            }
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw WhisperError.decoding
        }
    }
}
