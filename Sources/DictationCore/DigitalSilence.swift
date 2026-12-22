import Foundation

/// Exact digital zeros. A live microphone always carries some noise, so a first window
/// of `Int16 == 0` means a dead route, not a quiet room: the capture rebuilds its engine
/// once. Bluetooth headsets are exempt: their call profile often starts with zeros.
/// The live guard never ends a hold; only `verdict` at release can fail it.
public enum DigitalSilence: Equatable, Sendable {
    case listening(zeros: Int, rebuilds: Rebuilds)
    /// A nonzero sample inside the window: decided for the rest of this attempt.
    case signal
    /// The first window held only zeros: rebuild the engine once within this hold.
    case restart
    /// A full window of zeros with no rebuild left. Stops further rebuilds; the hold
    /// still ends on key-up and the release verdict decides.
    case silent

    public enum Rebuilds: Sendable { case one, none }

    public enum Event: Equatable, Sendable {
        case samples([Int16])
        /// The rebuilt engine runs: its samples get a fresh window.
        case restarted
    }

    /// 250 ms at 16 kHz: about three 4096-frame taps at 48 kHz, which covers the
    /// converter's priming and a device's start-up ramp, while a rebuild still keeps
    /// most of the first words.
    public static let window = 4_000
    public static let userMessage = "Microphone delivers silence"

    /// Hands-free Bluetooth warms up with zeros; rebuilding would only restart that.
    public static func start(for transport: InputDevice.Transport) -> Self {
        switch transport {
        case .bluetooth: return .listening(zeros: 0, rebuilds: .none)
        case .usb, .wired, .builtIn, .other: return .listening(zeros: 0, rebuilds: .one)
        }
    }

    public func resolve(_ event: Event) -> Self {
        switch (self, event) {
        case (.listening(let zeros, let rebuilds), .samples(let samples)):
            let leading = samples.prefix { $0 == 0 }.count
            switch (zeros + leading >= Self.window, leading < samples.count, rebuilds) {
            case (true, _, .one): return .restart
            case (true, _, .none): return .silent
            case (false, true, _): return .signal
            case (false, false, _): return .listening(zeros: zeros + leading, rebuilds: rebuilds)
            }
        case (.restart, .restarted): return .listening(zeros: 0, rebuilds: .none)
        case (_, .samples), (_, .restarted): return self
        }
    }

    /// The final capture of a hold. Silent only if every sample is an exact zero:
    /// any signal goes to the server together with its leading zeros.
    package static func verdict(_ samples: [Int16]) -> Self {
        switch (samples.count >= window, samples.contains { $0 != 0 }) {
        case (true, false): return .silent
        case (_, true): return .signal
        case (false, false): return .listening(zeros: samples.count, rebuilds: .none)
        }
    }
}
