import Testing
import Foundation
@testable import DictationCore

@Suite struct WhisperReadinessTests {
    @Test func slowHealthProbeConsumesTheDeadline() async {
        var instant = ContinuousClock.now
        var probes = 0
        let ready = await WhisperClient.pollReady(until: instant + .seconds(0.05), pollInterval: 0.01, now: { instant }) {
            probes += 1
            instant += .seconds(1)
            return probes > 1
        }
        #expect(!ready)
        #expect(probes == 1)
    }

    @Test func readyReplyAfterDeadlineIsTooLate() async {
        var instant = ContinuousClock.now
        let ready = await WhisperClient.pollReady(until: instant + .seconds(1), pollInterval: 0.1, now: { instant }) {
            instant += .seconds(2)
            return true
        }
        #expect(!ready)
    }
}

@Suite struct WhisperRequestFactoryTests {

    private let baseURL = URL(string: "https://whisper.example.com:9443")!

    @Test func healthRequestShape() {
        let request = WhisperRequestFactory.healthRequest(baseURL: baseURL)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://whisper.example.com:9443/health")
        #expect(request.httpBody == nil)
    }

    @Test func startRequestShape() {
        let request = WhisperRequestFactory.startRequest(baseURL: baseURL)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://whisper.example.com:9443/start")
    }

    @Test func transcribeRequestShape() {
        let wav = Data([0x52, 0x49, 0x46, 0x46]) // "RIFF"
        let request = WhisperRequestFactory.transcribeRequest(
            baseURL: baseURL,
            wavData: wav,
            language: .de
        )

        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://whisper.example.com:9443/transcribe")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "audio/wav")
        #expect(request.value(forHTTPHeaderField: "X-Language") == "de")
        #expect(request.httpBody == wav)
    }

    @Test func transcriptionBudgetCoversOnePendingPreviewAndScalesBeyondThreeMinutes() {
        func budget(_ seconds: Int) -> TimeInterval {
            let wav = Data(count: 44 + seconds * 16_000 * 2)
            return WhisperRequestFactory.transcribeRequest(
                baseURL: baseURL, wavData: wav, language: .auto
            ).timeoutInterval
        }
        #expect(budget(30) == 30)
        #expect(budget(180) >= 0.25 * (180 + 30))
        #expect(budget(300) > budget(180))
    }

    @Test func transcribeLanguageHeaderVaries() {
        for language in WhisperLanguage.allCases {
            let request = WhisperRequestFactory.transcribeRequest(
                baseURL: baseURL,
                wavData: Data(),
                language: language
            )
            #expect(request.value(forHTTPHeaderField: "X-Language") == language.rawValue)
        }
    }

    @Test func baseURLWithTrailingPathIsPreserved() {
        let prefixed = URL(string: "https://example.test:9443/api")!
        let request = WhisperRequestFactory.healthRequest(baseURL: prefixed)
        #expect(request.url?.absoluteString == "https://example.test:9443/api/health")
    }

    @Test func dictionaryGetAndPutRequestShape() throws {
        let getReq = WhisperRequestFactory.dictionaryGetRequest(baseURL: baseURL)
        #expect(getReq.httpMethod == "GET")
        #expect(getReq.url?.absoluteString == "https://whisper.example.com:9443/dictionary")

        let dict = WhisperDictionary(words: ["Supabase"], replacements: ["Super base": "Supabase"])
        let putReq = try WhisperRequestFactory.dictionaryPutRequest(baseURL: baseURL, dictionary: dict)
        #expect(putReq.httpMethod == "PUT")
        #expect(putReq.url?.absoluteString == "https://whisper.example.com:9443/dictionary")
        #expect(putReq.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let decoded = try JSONDecoder().decode(WhisperDictionary.self, from: #require(putReq.httpBody))
        #expect(decoded == dict)
    }
}

@Suite struct HealthResponseTests {

    @Test func explicitReadyFlagWins() throws {
        let ready = try JSONDecoder().decode(
            HealthResponse.self,
            from: Data(#"{"model":"m","state":"ready","ready":true}"#.utf8)
        )
        #expect(ready.isReady == true)

        let notReady = try JSONDecoder().decode(
            HealthResponse.self,
            from: Data(#"{"model":"m","state":"sleeping","ready":false}"#.utf8)
        )
        #expect(notReady.isReady == false)
    }

    @Test func missingReadyFieldFallsBackToState() throws {
        // The server sometimes reports readiness via state alone; decoding must
        // tolerate the absent flag and treat state==ready as ready.
        let up = try JSONDecoder().decode(
            HealthResponse.self,
            from: Data(#"{"state":"ready"}"#.utf8)
        )
        #expect(up.ready == nil)
        #expect(up.isReady == true)

        let down = try JSONDecoder().decode(
            HealthResponse.self,
            from: Data(#"{"state":"sleeping"}"#.utf8)
        )
        #expect(down.isReady == false)
    }
}
