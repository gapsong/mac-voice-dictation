import Foundation

/// Language hint sent to the whisper backend via the `X-Language` header.
public enum WhisperLanguage: String, CaseIterable, Codable, Sendable {
    case de
    case en
    case auto

    /// Human-readable label for menu display.
    public var displayName: String {
        switch self {
        case .de: return "German (de)"
        case .en: return "English (en)"
        case .auto: return "Auto-detect"
        }
    }
}

/// Server state as reported by `GET /health` and `POST /start`.
public enum WhisperServerState: String, Codable, Sendable {
    case sleeping
    case ready
}

/// Decoded `GET /health` (and `POST /start`) response.
///
/// The backend boots asleep by design (0 GPU); `state` transitions to `ready`
/// once the model is loaded.
public struct HealthResponse: Codable, Equatable, Sendable {
    public let model: String?
    public let state: WhisperServerState
    /// The server sometimes omits `ready` and reports readiness via `state`
    /// alone (e.g. `{"state":"ready"}`). Optional so decoding tolerates that;
    /// use `isReady` rather than reading this directly.
    public let ready: Bool?

    public init(model: String?, state: WhisperServerState, ready: Bool? = nil) {
        self.model = model
        self.state = state
        self.ready = ready
    }

    /// Whether the model is loaded and can transcribe. Trusts an explicit
    /// `ready` flag when present, otherwise falls back to `state == .ready`, so
    /// a `{"state":"ready"}` body without the flag is correctly treated as up.
    public var isReady: Bool {
        ready ?? (state == .ready)
    }
}

/// Decoded `POST /transcribe` response.
public struct TranscribeResponse: Codable, Equatable, Sendable {
    public let text: String
    public let language: String?
    public let ms: Double?
    /// Only servers that know `X-Echo-Reference` send it, and only for that request.
    public let echo: EchoReport?

    public init(text: String, language: String?, ms: Double?, echo: EchoReport? = nil) {
        self.text = text
        self.language = language
        self.ms = ms
        self.echo = echo
    }

    private enum CodingKeys: String, CodingKey { case text, language, ms, echo }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        language = try container.decodeIfPresent(String.self, forKey: .language)
        ms = try container.decodeIfPresent(Double.self, forKey: .ms)
        do {
            echo = try container.decodeIfPresent(EchoReport.self, forKey: .echo)
        } catch is DecodingError {
            // The transcript is what matters: an unreadable report must not lose it.
            echo = .unreadable
        }
    }
}

/// What the server did with the echo reference, for the hold log.
public struct EchoReport: Codable, Equatable, Sendable {
    public let applied: Bool
    /// `cancelled`, `silent_reference`, `no_echo_found`, `no_gain` or `not_sent`.
    public let reason: String
    public let reductionDb: Double?
    public let lagMs: Double?

    public static let unreadable = EchoReport(applied: false, reason: "unreadable", reductionDb: nil, lagMs: nil)

    public init(applied: Bool, reason: String, reductionDb: Double?, lagMs: Double?) {
        self.applied = applied
        self.reason = reason
        self.reductionDb = reductionDb
        self.lagMs = lagMs
    }

    private enum CodingKeys: String, CodingKey {
        case applied, reason
        case reductionDb = "reduction_db"
        case lagMs = "lag_ms"
    }
}

/// Custom vocabulary (`words` -> Whisper `initial_prompt`) and post-transcription
/// word-boundary `replacements` (`wrong -> right`), synced with `GET/PUT /dictionary`.
public struct WhisperDictionary: Codable, Equatable, Sendable {
    public var words: [String]
    public var replacements: [String: String]

    public init(words: [String] = [], replacements: [String: String] = [:]) {
        self.words = words
        self.replacements = replacements
    }

    /// Parses comma- or newline-separated words, trimming whitespace and
    /// deduplicating case-insensitively while preserving first-seen order.
    public static func parseWords(_ text: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in text.components(separatedBy: CharacterSet(charactersIn: ",\n\r")) {
            let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else { continue }
            let key = word.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(word)
        }
        return result
    }

    public static func formatWords(_ words: [String]) -> String {
        words.joined(separator: "\n")
    }

    public struct ParsedReplacements: Equatable, Sendable {
        public let replacements: [String: String]
        public let invalidLines: [String]

        public init(replacements: [String: String], invalidLines: [String]) {
            self.replacements = replacements
            self.invalidLines = invalidLines
        }
    }

    /// Parses one replacement per line in the form `wrong -> right`,
    /// `wrong → right`, `wrong => right`, or `wrong = right`. Blank lines and
    /// `#` comments are ignored; malformed lines are reported rather than dropped.
    public static func parseReplacements(_ text: String) -> ParsedReplacements {
        var map: [String: String] = [:]
        var canonicalKeyByLower: [String: String] = [:]
        var invalid: [String] = []
        let separators = ["->", "→", "=>", "="]

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }

            var split: (String, String)?
            for sep in separators {
                if let range = line.range(of: sep) {
                    let left = line[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    let right = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    split = (left, right)
                    break
                }
            }

            guard let (left, right) = split, !left.isEmpty, !right.isEmpty else {
                invalid.append(line)
                continue
            }
            let lower = left.lowercased()
            if let prior = canonicalKeyByLower[lower] {
                map.removeValue(forKey: prior)
            }
            canonicalKeyByLower[lower] = left
            map[left] = right
        }

        return ParsedReplacements(replacements: map, invalidLines: invalid)
    }

    public static func formatReplacements(_ replacements: [String: String]) -> String {
        replacements
            .sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .map { "\($0.key) -> \($0.value)" }
            .joined(separator: "\n")
    }
}

/// Errors surfaced by the whisper client. Each maps to a user-visible status;
/// the client never traps, so the menu bar can always show something.
public enum WhisperError: Error, Equatable, Sendable {
    /// Proxy reachable but backend down (HTTP 502).
    case backendDown
    /// Model not ready (HTTP 500/503). Final transcription retries up to three times.
    case notReady
    /// Backend returned an empty transcription.
    case emptyText
    /// Non-success HTTP status we do not special-case.
    case httpStatus(Int)
    /// Response body could not be decoded.
    case decoding
    /// Network failure / timeout / host unreachable (e.g. whisper-service not
    /// running).
    case unreachable(String)

    public var userMessage: String {
        switch self {
        case .backendDown: return "Whisper backend is down (502)"
        case .notReady: return "Model still loading, try again"
        case .emptyText: return "No speech detected"
        case .httpStatus(let code): return "Server error (HTTP \(code))"
        case .decoding: return "Bad response from server"
        case .unreachable: return "Server unreachable (whisper-service running?)"
        }
    }
}
