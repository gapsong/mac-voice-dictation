import Foundation

/// Builds the HTTP requests for the whisper contract. Split out from the
/// networking so request shaping (URL, method, headers, content-type, body)
/// can be unit-tested without hitting the network.
public enum WhisperRequestFactory {

    public enum RequestError: Error, Equatable {
        case invalidBaseURL
    }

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

    /// `POST /transcribe` with `Content-Type: audio/wav`, `X-Language` header,
    /// and the WAV bytes as the body.
    public static func transcribeRequest(
        baseURL: URL,
        wavData: Data,
        language: WhisperLanguage
    ) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("transcribe"))
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.setValue(language.rawValue, forHTTPHeaderField: "X-Language")
        // The wire format is always canonical 16 kHz mono Int16. Allow 0.25 s
        // per audio second plus 10 s for a pending 30 s preview and transport.
        let bytesPerSecond = Int(WavEncoder.defaultSampleRate) * MemoryLayout<Int16>.size
        let seconds = Double(max(0, wavData.count - 44)) / Double(bytesPerSecond)
        request.timeoutInterval = max(30, 0.25 * seconds + 10)
        request.httpBody = wavData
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
        guard let wav = try? WavEncoder.encode(samples: window), !Task.isCancelled else { return nil }
        let sent = await trace?.previewSent()
        guard !Task.isCancelled else { return nil }
        let result = try? await transcribeOnce(wavData: wav, language: language)
        if let sent { await trace?.previewFinished(since: sent) }
        return result?.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `POST /transcribe`. Retries a bounded number of times on a not-ready
    /// backend (HTTP 500/503) with exponential backoff, since even just after a
    /// "ready" health the very first transcribe can race the model swap-in.
    public func transcribe(
        wavData: Data,
        language: WhisperLanguage,
        trace: HoldTrace? = nil
    ) async throws -> TranscribeResponse {
        var backoff: UInt64 = 500_000_000
        for attempt in 0..<WhisperClient.maxTranscribeAttempts {
            do {
                await trace?.attempt(bytes: wavData.count)
                return try await transcribeOnce(wavData: wavData, language: language, trace: trace)
            } catch WhisperError.notReady {
                if attempt == WhisperClient.maxTranscribeAttempts - 1 {
                    throw WhisperError.notReady
                }
                try? await Task.sleep(nanoseconds: backoff)
                backoff = min(backoff * 2, 4_000_000_000)
            }
        }
        // Unreachable (the loop either returns or throws), but keeps the
        // compiler happy about exhaustiveness.
        throw WhisperError.notReady
    }

    /// Total attempts (initial + retries) `transcribe` makes on a not-ready
    /// backend before surfacing `.notReady`.
    static let maxTranscribeAttempts = 4

    private func transcribeOnce(
        wavData: Data,
        language: WhisperLanguage,
        trace: HoldTrace? = nil
    ) async throws -> TranscribeResponse {
        let request = WhisperRequestFactory.transcribeRequest(
            baseURL: baseURL,
            wavData: wavData,
            language: language
        )
        let (data, response) = try await perform(request)

        guard let http = response as? HTTPURLResponse else {
            throw WhisperError.decoding
        }
        await trace?.received(status: http.statusCode)
        // A transcribe before the model has finished loading fails server-side.
        // Map 502 to backendDown; 500 and 503 are the transient not-ready race
        // (the server 500s with "NoneType has no attribute transcribe" when the
        // model is not yet loaded), which the retry loop above rides out.
        if http.statusCode == 502 { throw WhisperError.backendDown }
        if http.statusCode == 500 || http.statusCode == 503 { throw WhisperError.notReady }
        guard (200..<300).contains(http.statusCode) else {
            throw WhisperError.httpStatus(http.statusCode)
        }

        let decoded = try decode(TranscribeResponse.self, from: data)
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
        if http.statusCode == 502 { throw WhisperError.backendDown }
        guard (200..<300).contains(http.statusCode) else {
            throw WhisperError.httpStatus(http.statusCode)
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
