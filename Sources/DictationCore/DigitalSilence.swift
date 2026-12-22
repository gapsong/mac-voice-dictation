import Foundation

/// Exact digital zeros at the start of a hold. A live microphone always carries some
/// noise, so a whole window of `Int16 == 0` means a dead route, not a quiet room.
/// One rebuild per hold; silence after it ends the hold without a server request.
public enum DigitalSilence: Equatable, Sendable {
    case listening(zeros: Int, attempt: Attempt)
    /// A nonzero sample inside the window: decided for the rest of this attempt.
    case signal
    /// The first window held only zeros: rebuild the engine once within this hold.
    case restart
    /// Still only zeros after the rebuild.
    case silent

    public enum Attempt: Sendable { case first, rebuilt }

    public enum Event: Equatable, Sendable {
        case samples([Int16])
        /// The rebuilt engine runs: its samples get a fresh window.
        case restarted
    }

    /// 250 ms at 16 kHz: about three 4096-frame taps at 48 kHz, which covers the
    /// converter's priming and a device's start-up ramp, while a rebuild still keeps
    /// most of the first words.
    public static let window = 4_000
    public static let start = Self.listening(zeros: 0, attempt: .first)
    public static let userMessage = "Microphone delivers silence"

    public func resolve(_ event: Event) -> Self {
        switch (self, event) {
        case (.listening(let zeros, let attempt), .samples(let samples)):
            let leading = samples.prefix { $0 == 0 }.count
            switch (zeros + leading >= Self.window, leading < samples.count, attempt) {
            case (true, _, .first): return .restart
            case (true, _, .rebuilt): return .silent
            case (false, true, _): return .signal
            case (false, false, _): return .listening(zeros: zeros + leading, attempt: attempt)
            }
        case (.restart, .restarted): return .listening(zeros: 0, attempt: .rebuilt)
        case (_, .samples), (_, .restarted): return self
        }
    }

    /// The final capture of a hold. At release no rebuild is left.
    package static func verdict(_ samples: [Int16]) -> Self {
        listening(zeros: 0, attempt: .rebuilt).resolve(.samples(samples))
    }
}
