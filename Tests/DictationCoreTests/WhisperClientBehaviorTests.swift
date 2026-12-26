import Testing
import Foundation
@testable import DictationCore

/// A stub URLProtocol that returns scripted responses so the client's
/// error-mapping and retry logic can be exercised without a real server.
final class StubURLProtocol: URLProtocol {
    /// (statusCode, body) per request, consumed in order. Set before each test.
    nonisolated(unsafe) static var responses: [(Int, Data)] = []
    nonisolated(unsafe) static var requests: [URLRequest] = []
    static var requestCount: Int { requests.count }
    nonisolated(unsafe) static var holdPreview: (() async -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let index = Self.requestCount
        Self.requests.append(request)
        let (status, body): (Int, Data)
        if index < Self.responses.count {
            (status, body) = Self.responses[index]
        } else {
            (status, body) = Self.responses.last ?? (200, Data())
        }
        if index == 1, let hold = Self.holdPreview {
            Task {
                await hold()
                reply(status, body)
            }
        } else {
            reply(status, body)
        }
    }

    private func reply(_ status: Int, _ body: Data) {
        if status == 0 { // Script a transport timeout, not an HTTP response.
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    // URLSession can replace the original body with a stream.
    static func requestBody(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try #require(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { return data }
            data.append(buffer, count: count)
        }
    }
}

/// Serialized because the stub protocol shares process-wide static state.
@Suite(.serialized)
struct WhisperClientBehaviorTests {

    private let baseURL = URL(string: "https://whisper.example.com:9443")!

    private func makeClient(_ responses: [(Int, Data)]) -> WhisperClient {
        StubURLProtocol.responses = responses
        StubURLProtocol.requests = []
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        return WhisperClient(baseURL: baseURL, session: session)
    }

    @Test(arguments: [
        (500, "", 2, nil as String?), (503, "", 2, nil),
        (502, "", 1, "backendDown"), (0, "", 1, "unreachable"), (429, "", 1, "httpStatus"),
        (200, "", 1, "emptyText"), (200, "[music]", 1, "emptyText"), (200, "music", 1, nil),
    ])
    @MainActor func finalOutcomes(code: Int, text: String, attempts: Int, error: String?) async {
        let client = makeClient([
            (200, Data(#"{"state":"ready"}"#.utf8)), (code, Data(#"{"text":"\#(text)"}"#.utf8)),
            (200, Data(#"{"text":"retry"}"#.utf8)),
        ])
        let trace = HoldTrace(hotkey: "F13", baseURL: baseURL) { .init(name: nil, uid: nil) }
        var pasted: [String] = [], failures = 0
        await FinalTranscription.start(
            preview: nil, samples: [1], client: client, language: .de, trace: trace,
            status: { trace.status($0) }, insert: { pasted.append($0) }, failure: { _ in failures += 1 }
        ).value
        #expect(trace.record.final.attempts == attempts)
        #expect(trace.record.final.error == error)
        #expect(failures == (error == nil ? 0 : 1))
        let accepted = attempts == 2 ? "retry" : text
        #expect(pasted == (error == nil ? [accepted] : []))
        #expect(StubURLProtocol.requests.map(\.url?.path) == ["/health"] + Array(repeating: "/transcribe", count: attempts))
    }

    @Test(arguments: [500, 200])
    @MainActor func cancelDuringWarmUp(code: Int) async {
        let client = makeClient([(code, Data(#"{"state":"sleeping"}"#.utf8)),
                                 (200, Data(#"{"state":"ready"}"#.utf8))])
        var states: [AppStatus] = []
        var task: Task<Void, Never>?
        task = FinalTranscription.start(
            preview: nil, samples: [1], client: client, language: .auto,
            status: { state in
                states.append(state)
                if state == .warmingUp { task?.cancel() }
            }, insert: { _ in Issue.record("Cancelled final pasted") },
            failure: { Issue.record($0) }
        )
        await task?.value
        #expect(states == [.transcribing, .warmingUp])
        #expect(StubURLProtocol.requests.map(\.url?.path) == ["/health"])
    }

    @Test(arguments: [499, 500, 502, 503])
    func healthNeverUsesTranscriptionRetries(code: Int) async {
        let client = makeClient([(code, Data())])
        let expected: WhisperError = code == 502 ? .backendDown : .httpStatus(code)
        await #expect(throws: expected) { _ = try await client.health() }
        #expect(StubURLProtocol.requestCount == 1)
    }

    @Test @MainActor func quietPreviewAndFinalBoostOnlyTheWireAudio() async throws {
        let ready = Data(#"{"state":"ready"}"#.utf8)
        let client = makeClient([
            (200, ready), (200, Data(#"{"text":"Draft"}"#.utf8)),
            (200, ready), (200, Data(#"{"text":""}"#.utf8)),
        ])
        let hold = HoldTrace(hotkey: "F13", baseURL: baseURL, device: { .init(name: nil, uid: nil) })
        let samples: [Int16] = [46, -46]
        let expected = try WavEncoder.encode(samples: [3277, -3277])
        _ = await client.preview(samples: samples, language: .de, trace: hold)
        hold.release(committed: true, reason: "key_up", samples: samples)
        await FinalTranscription.start(
            preview: nil, samples: samples, client: client, language: .de, trace: hold,
            status: { _ in }, insert: { _ in Issue.record("Empty response pasted") },
            failure: { #expect($0 as? WhisperError == .emptyText) }
        ).value
        let requests = StubURLProtocol.requests.filter { $0.url?.path == "/transcribe" }
        try #require(requests.count == 2)
        #expect(try StubURLProtocol.requestBody(requests[0]) == expected, "quiet preview")
        #expect(try StubURLProtocol.requestBody(requests[1]) == expected, "quiet final")
        let gain = try #require(hold.record.input.gainDb)
        #expect(abs(gain - 37.05) < 0.01)
        #expect(hold.samples == samples)
    }

    @Test @MainActor func logDistinguishesFailedGateChecksDraftsAndRejectedFinal() async throws {
        let ready = Data(#"{"state":"ready"}"#.utf8)
        let client = makeClient([
            (200, Data(#"{"state":"sleeping"}"#.utf8)),
            (200, ready), (200, Data(#"{"text":"  Draft  "}"#.utf8)),
            (200, ready), (503, Data()),
            (200, Data(#"{"text":"Subtitles by the community.","ms":74}"#.utf8)),
        ])
        let hold = HoldTrace(hotkey: "F13", baseURL: baseURL, device: { .init(name: nil, uid: nil) })
        let samples = [Int16](repeating: 0, count: 16000)
        let preview = LivePreviewScheduler(
            trace: hold, snapshot: { samples },
            request: { await client.preview(samples: $0, language: .auto, trace: hold) }, display: { _ in }
        )
        preview.start(interval: .three)
        await preview.tick()?.value
        #expect(hold.record.preview.requestsSent == 0)
        let tick = try #require(preview.tick())
        #expect(preview.tick() == nil)
        await tick.value
        #expect(hold.record.preview.requestsSent == 1)
        #expect(hold.record.preview.skippedBusyTicks == 1)
        #expect(hold.record.preview.repliesShown == 1)
        #expect(hold.record.preview.lastText == "Draft")
        hold.release(committed: true, reason: "key_up", samples: samples)
        await FinalTranscription.start(
            preview: preview, samples: samples, client: client, language: .auto, trace: hold,
            status: { hold.status($0) }, insert: { _ in Issue.record("Rejected text was pasted") },
            failure: { #expect($0 as? WhisperError == .emptyText) }
        ).value
        let final = hold.record.final
        #expect(final.requestSent && !final.inserted)
        #expect(final.wavBytes == 32044)
        #expect(final.attempts == 2)
        #expect(final.httpStatus == 200)
        #expect(final.serverMs == 74)
        #expect(final.rawText == "Subtitles by the community.")
        #expect(final.filterVerdict == "rejected")
        #expect(final.matchedPattern == "subtitle_credit_en")
        #expect(final.error == "emptyText")
        #expect(final.userMessage == WhisperError.emptyText.userMessage)
    }

    @Test @MainActor func releaseWhilePreviewIsPendingPastesOnlyFullFinal() async throws {
        let ready = Data(#"{"state":"ready"}"#.utf8)
        let client = makeClient([
            (200, ready), (200, Data(#"{"text":"late draft"}"#.utf8)),
            (200, ready), (200, Data(#"{"text":"Final"}"#.utf8)),
        ])
        let (stream, replies) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var pending = stream.makeAsyncIterator()
        StubURLProtocol.holdPreview = { await withCheckedContinuation { replies.yield($0) } }
        defer { StubURLProtocol.holdPreview = nil }
        let samples = [Int16](repeating: 5000, count: 180 * 16_000)
        var displayed: [String?] = []
        var pasted: [String] = []
        var states: [AppStatus] = [.recording]
        let preview = LivePreviewScheduler(
            snapshot: { samples },
            request: { pcm in
                // Simulate a transport that finishes even after cancellation.
                defer { replies.finish() }
                return await Task { await client.preview(samples: pcm, language: .de) }.value
            },
            display: { displayed.append($0) }
        )
        preview.start(interval: .three)
        let draft = try #require(preview.tick())
        let pendingReply = await pending.next()
        let reply = try #require(pendingReply)
        #expect(preview.tick() == nil)
        let final = FinalTranscription.start(
            preview: preview, samples: samples, client: client, language: .de,
            encode: { pcm in
                #expect(!Thread.isMainThread)
                return try WavEncoder.encode(samples: pcm)
            },
            status: { states.append($0) }, insert: { pasted.append($0) }, failure: { Issue.record($0) }
        )
        #expect(states.last == .transcribing)
        #expect(draft.isCancelled)
        #expect(displayed == [nil])
        await final.value
        #expect(pasted == ["Final"])
        reply.resume()
        await draft.value
        #expect(displayed == [nil])
        #expect(pasted == ["Final"])
        let sent = StubURLProtocol.requests
        let paths = sent.map { $0.url?.path }
        try #require(paths == ["/health", "/transcribe", "/health", "/transcribe"])
        let previewBody = try StubURLProtocol.requestBody(sent[1])
        let windowBytes = 44 + 30 * 16_000 * 2
        #expect(previewBody.count == windowBytes)
        let body = try StubURLProtocol.requestBody(sent[3])
        let expected = try WavEncoder.encode(samples: samples)
        #expect(body == expected)
        #expect(sent[3].timeoutInterval >= 0.25 * (180 + 30))
        #expect(sent[3].timeoutInterval == 55)
        #expect(sent[1].timeoutInterval == 30)
    }

    @Test func longPreviewSendsOnlyLastWindow() async throws {
        let client = makeClient([
            (200, Data(#"{"state":"ready"}"#.utf8)),
            (200, Data(#"{"text":"draft"}"#.utf8)),
        ])
        let tail = [Int16](repeating: 5000, count: 30 * 16_000)
        let samples = [Int16](repeating: 9000, count: 150 * 16_000) + tail
        let expected = try WavEncoder.encode(samples: tail)
        let draft = await client.preview(samples: samples, language: .auto)
        #expect(draft == "draft")
        let request = try #require(StubURLProtocol.requests.last)
        let body = try StubURLProtocol.requestBody(request)
        #expect(body.count == expected.count, "sent \(body.count) bytes instead of \(expected.count)")
        #expect(body == expected)
    }

    @Test func previewSkipsSleepingServerThenAcceptsReadyWithoutFlag() async {
        let client = makeClient([
            (200, Data(#"{"state":"sleeping"}"#.utf8)),
            (200, Data(#"{"state":"ready"}"#.utf8)),
            (200, Data(#"{"text":"  Hallo  "}"#.utf8)),
        ])
        let cold = await client.preview(samples: [1], language: .de)
        #expect(cold == nil)
        #expect(StubURLProtocol.requestCount == 1)
        let warm = await client.preview(samples: [1], language: .de)
        #expect(warm == "Hallo")
        #expect(StubURLProtocol.requestCount == 3)
    }

    @Test func previewDropsFailuresAndArtifactsWithoutRetryingOrConsumingFinal() async throws {
        let failures: [(Int, Data)] = [
            (0, Data()), (500, Data()), (502, Data()), (503, Data()),
            (200, Data(#"{"text":"   "}"#.utf8)),
            (200, Data(#"{"text":"Untertitelung des ZDF, 2020"}"#.utf8)),
        ]
        for failure in failures {
            let client = makeClient([
                (200, Data(#"{"state":"ready"}"#.utf8)), failure,
                (200, Data(#"{"text":"Final"}"#.utf8)),
            ])
            let draft = await client.preview(samples: [1], language: .auto)
            #expect(draft == nil)
            #expect(StubURLProtocol.requestCount == 2)
            let final = try await client.transcribe(wavData: Data(), language: .auto)
            #expect(final.text == "Final")
        }
    }

    @Test func transcribeSuccess() async throws {
        let json = #"{"text":"hallo welt","language":"de","ms":123.4}"#
        let client = makeClient([(200, Data(json.utf8))])

        let result = try await client.transcribe(wavData: Data(), language: .de)
        #expect(result.text == "hallo welt")
        #expect(result.language == "de")
    }

    @Test func transcribeEmptyTextThrows() async {
        let client = makeClient([(200, Data(#"{"text":"   ","language":"de","ms":1}"#.utf8))])
        await #expect(throws: WhisperError.emptyText) {
            _ = try await client.transcribe(wavData: Data(), language: .de)
        }
    }

    @Test func transcribeBackendDownThrows() async {
        let client = makeClient([(502, Data())])
        await #expect(throws: WhisperError.backendDown) {
            _ = try await client.transcribe(wavData: Data(), language: .en)
        }
    }

    @Test func transcribeSucceedsOnFourthAttempt() async throws {
        let client = makeClient([
            (503, Data()), (503, Data()), (503, Data()),
            (200, Data(#"{"text":"ok","language":"en","ms":2}"#.utf8)),
        ])
        let result = try await client.transcribe(wavData: Data(), language: .en)
        #expect(result.text == "ok")
        #expect(StubURLProtocol.requestCount == 4)
    }

    @Test func transcribeRetriesOn500ThenSucceeds() async throws {
        // The server 500s ("NoneType has no attribute transcribe") when audio
        // arrives before the model finishes loading. That is the retryable race,
        // not a hard failure - the retry should ride it out.
        let client = makeClient([
            (500, Data()),
            (200, Data(#"{"text":"ready now","language":"en","ms":5}"#.utf8)),
        ])
        let result = try await client.transcribe(wavData: Data(), language: .en)
        #expect(result.text == "ready now")
        #expect(StubURLProtocol.requestCount == 2)
    }

    @Test func transcribeGivesUpAfterBoundedNotReadyRetries() async {
        // Persistent 500s should surface .notReady after a bounded number of
        // attempts rather than looping forever.
        let client = makeClient([(500, Data())])
        await #expect(throws: WhisperError.notReady) {
            _ = try await client.transcribe(wavData: Data(), language: .en)
        }
        #expect(StubURLProtocol.requestCount == 4)
    }

    @Test func waitUntilReadyReturnsTrueAfterNPolls() async {
        // Two sleeping health responses, then ready: waitUntilReady should poll
        // health three times and report ready.
        let sleeping = Data(#"{"model":"m","state":"sleeping","ready":false}"#.utf8)
        let ready = Data(#"{"model":"m","state":"ready","ready":true}"#.utf8)
        let client = makeClient([
            (200, sleeping),
            (200, sleeping),
            (200, ready),
        ])
        let up = await client.waitUntilReady(timeout: 5, pollInterval: 0.01)
        #expect(up == true)
        #expect(StubURLProtocol.requestCount == 3)
    }

    @Test func waitUntilReadyTimesOutWhenNeverReady() async {
        let sleeping = Data(#"{"model":"m","state":"sleeping","ready":false}"#.utf8)
        let client = makeClient([(200, sleeping)])
        let up = await client.waitUntilReady(timeout: 0.05, pollInterval: 0.01)
        #expect(up == false)
    }

    @Test func waitUntilReadyTreatsStateReadyWithoutFlagAsReady() async {
        // {"state":"ready"} with no `ready` field must still count as ready.
        let client = makeClient([(200, Data(#"{"state":"ready"}"#.utf8))])
        let up = await client.waitUntilReady(timeout: 1, pollInterval: 0.01)
        #expect(up == true)
    }

    @Test func healthDecodes() async throws {
        let client = makeClient([
            (200, Data(#"{"model":"large-v3-turbo","state":"ready","ready":true}"#.utf8)),
        ])
        let health = try await client.health()
        #expect(health.state == .ready)
        #expect(health.ready == true)
        #expect(health.model == "large-v3-turbo")
    }

    @Test func startDecodes() async throws {
        let client = makeClient([
            (200, Data(#"{"model":"large-v3-turbo","state":"ready","ready":true}"#.utf8)),
        ])
        let health = try await client.start()
        #expect(health.state == .ready)
    }

    @Test func dictionaryFetchAndSaveRoundTrip() async throws {
        let client = makeClient([
            (200, Data(#"{"words":["north"],"replacements":{"sea":"see"}}"#.utf8)),
            (200, Data(#"{"words":["North","South"],"replacements":{"sea":"see"}}"#.utf8)),
        ])
        var edited = try await client.fetchDictionary()
        #expect(edited == WhisperDictionary(words: ["north"], replacements: ["sea": "see"]))
        edited.words.append("south")
        let saved = try await client.saveDictionary(edited)
        #expect(saved == WhisperDictionary(words: ["North", "South"], replacements: ["sea": "see"]))

        let requests = StubURLProtocol.requests
        try #require(requests.count == 2)
        #expect(requests.map(\.httpMethod) == ["GET", "PUT"])
        let endpoint = baseURL.appendingPathComponent("dictionary")
        #expect(requests.map(\.url) == [endpoint, endpoint])
        #expect(requests[1].value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try StubURLProtocol.requestBody(requests[1])
        #expect(try JSONDecoder().decode(WhisperDictionary.self, from: body) == edited)
    }

    @Test func dictionary404SurfacesHttpStatus() async {
        let client = makeClient([(404, Data())])
        await #expect(throws: WhisperError.httpStatus(404)) {
            _ = try await client.fetchDictionary()
        }
    }
}

/// Music cancellation end to end: the final request with the reference, and old servers.
struct EchoServerRow: CustomTestStringConvertible, Sendable {
    let name: String
    let replies: [(Int, String)]
    /// `true` for each /transcribe that carried the header and the stereo body.
    let sent: [Bool]
    let label: String
    let pasted: String?

    var testDescription: String { name }

    static let echoReply = #"{"text":"Hallo","echo":{"applied":true,"reason":"cancelled","reduction_db":14.5,"lag_ms":42}}"#
    static let rows: [EchoServerRow] = [
        .init(name: "new server cancels", replies: [(200, echoReply)], sent: [true], label: "captured", pasted: "Hallo"),
        .init(name: "old server rejects stereo (400): mono once more", replies: [(400, "{}"), (200, #"{"text":"Hallo"}"#)],
              sent: [true, false], label: "server_unsupported", pasted: "Hallo"),
        .init(name: "old server mixes both channels (no echo): mono once more",
              replies: [(200, #"{"text":"la la la"}"#), (200, #"{"text":"Hallo"}"#)],
              sent: [true, false], label: "server_unsupported", pasted: "Hallo"),
        .init(name: "not ready retries keep the reference", replies: [(503, ""), (200, echoReply)],
              sent: [true, true], label: "captured", pasted: "Hallo"),
        .init(name: "400 on the mono retry too: fails, no loop", replies: [(400, "{}"), (400, "{}")],
              sent: [true, false], label: "server_unsupported", pasted: nil),
    ]
}

extension WhisperClientBehaviorTests {
    // Quiet enough that the request normalization changes channel 0.
    static let micPCM: [Int16] = [800, -800, 400, -400]
    static let referencePCM: [Int16] = [100, 200, 300, 400]

    @Test(arguments: EchoServerRow.rows)
    @MainActor func finalWithEchoReference(row: EchoServerRow) async throws {
        let client = makeClient([(200, Data(#"{"state":"ready"}"#.utf8))] + row.replies.map { ($0.0, Data($0.1.utf8)) })
        let trace = HoldTrace(hotkey: "F13", baseURL: baseURL) { .init(name: nil, uid: nil) }
        let echo = EchoReferenceInput(micStartNanos: 1_000) {
            .captured(ReferenceTrack(samples: Self.referencePCM, startNanos: 1_000))
        }
        var pasted: [String] = []
        await FinalTranscription.start(
            preview: nil, samples: Self.micPCM, client: client, language: .de, trace: trace, echo: echo,
            status: { _ in }, insert: { pasted.append($0) }, failure: { _ in }
        ).value
        let wire = LevelNormalizer.whisper.normalize(Self.micPCM).samples
        try #require(wire != Self.micPCM, "channel 0 must be the normalized request, not the raw capture")
        let mono = try WavEncoder.encode(samples: wire)
        let stereo = try WavEncoder.encode(channels: [wire, Self.referencePCM])
        let finals = StubURLProtocol.requests.filter { $0.url?.path == "/transcribe" }
        #expect(finals.map { $0.value(forHTTPHeaderField: "X-Echo-Reference") != nil } == row.sent)
        #expect(try finals.map { try StubURLProtocol.requestBody($0) } == row.sent.map { $0 ? stereo : mono })
        #expect(trace.record.input.echoReference == row.label)
        #expect(trace.record.final.attempts == row.sent.count)
        #expect(pasted == (row.pasted.map { [$0] } ?? []))
        let report = row.label == "captured" ? EchoReport(applied: true, reason: "cancelled", reductionDb: 14.5, lagMs: 42) : nil
        #expect(trace.record.final.echo == report)
    }

    @Test @MainActor func echoOffSendsTheMonoRequestAndLogsWhy() async throws {
        let client = makeClient([(200, Data(#"{"state":"ready"}"#.utf8)), (200, Data(#"{"text":"Hallo"}"#.utf8))])
        let trace = HoldTrace(hotkey: "F13", baseURL: baseURL) { .init(name: nil, uid: nil) }
        await FinalTranscription.start(
            preview: nil, samples: Self.micPCM, client: client, language: .de, trace: trace,
            echo: EchoReferenceInput(micStartNanos: 1_000) { .off(.unsupportedOutput) },
            status: { _ in }, insert: { _ in }, failure: { Issue.record($0) }
        ).value
        let finals = StubURLProtocol.requests.filter { $0.url?.path == "/transcribe" }
        try #require(finals.count == 1)
        #expect(finals[0].value(forHTTPHeaderField: "X-Echo-Reference") == nil)
        #expect(try StubURLProtocol.requestBody(finals[0])
                == WavEncoder.encode(samples: LevelNormalizer.whisper.normalize(Self.micPCM).samples))
        #expect(trace.record.input.echoReference == "unsupported_output")
    }
}
