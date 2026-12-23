import Foundation

public enum CaptureBinding: Equatable, Sendable {
    case unavailable
    case reuse(UInt32)
    case recreate(UInt32)

    /// Every start rebinds and reads the format again. Only an engine that is still
    /// fresh for the same device is reused; anything that happened to it while idle
    /// (route or configuration change) makes the next key-down build a new one.
    public static func resolve(engine: EngineFreshness, device: UInt32?) -> Self {
        guard let id = device, id != 0 else { return .unavailable }
        return engine == .fresh(id) ? .reuse(id) : .recreate(id)
    }

    /// Voice processing always runs on a new engine: a reused graph keeps its plain I/O unit.
    package func hosting(_ mode: CaptureMode) -> Self? {
        switch (self, mode) {
        case (.reuse(let id), .voiceProcessing): return .recreate(id)
        case (.reuse, _), (.recreate, _), (.unavailable, _): return nil
        }
    }

    /// A failed start on a reused graph gets one fresh attempt, never a loop.
    package var retryAfterStartFailure: Self? {
        guard case .reuse(let id) = self else { return nil }
        return .recreate(id)
    }

    /// Hold-log label: why this hold got a new engine, or that it reused the old one.
    package func engineLabel(_ engine: EngineFreshness) -> String {
        switch (self, engine) {
        case (.reuse, _): return "reused"
        case (.unavailable, _): return "none"
        case (.recreate, .stale(let reason)): return reason.rawValue
        case (.recreate, .absent): return "new"
        case (.recreate, .starting): return EngineFreshness.Reason.noBuffer.rawValue
        case (.recreate, .fresh): return "device_changed"
        }
    }
}

/// Whether the retained `AVAudioEngine` may serve the next hold. On macOS the engine
/// is also tied to the default output, so switching the output (AirPods put on) while
/// idle can leave a reused engine delivering exact zeros. Events arrive from any thread.
public enum EngineFreshness: Equatable, Sendable {
    case absent
    /// Our own bind/start window, until the first buffer: binding the input unit and
    /// starting the engine post configuration changes of their own (PR #24).
    case starting(UInt32)
    case fresh(UInt32)
    case stale(Reason)

    public enum Reason: String, Sendable {
        case configurationChanged = "configuration_changed"
        case outputRouteChanged = "output_route_changed"
        case inputRouteChanged = "input_route_changed"
        case startFailed = "start_failed"
        case noBuffer = "no_buffer"
        case digitalSilence = "digital_silence"
        /// Never reused: a retained voice-processing unit keeps the built-in mic in its
        /// quiet call mode for every other app.
        case voiceProcessing = "voice_processing"
    }

    public enum Route: Sendable { case input, output }

    public enum Event: Equatable, Sendable {
        case binding(UInt32)
        case firstBuffer
        case configurationChanged
        case routeChanged(Route)
        case startFailed
        case digitalSilence
        case mode(CaptureMode)
        case stopped
    }

    public func resolve(_ event: Event) -> Self {
        switch (self, event) {
        case (_, .binding(let id)): return .starting(id)
        case (_, .mode(.voiceProcessing)): return .stale(.voiceProcessing)
        case (_, .mode(.plain)), (_, .mode(.plainFallback)): return self
        case (.absent, _), (.stale, _): return self
        case (.starting(let id), .firstBuffer): return .fresh(id)
        case (.starting, .configurationChanged): return self
        case (.starting, .stopped): return .stale(.noBuffer)
        case (.fresh, .configurationChanged): return .stale(.configurationChanged)
        case (_, .routeChanged(.output)): return .stale(.outputRouteChanged)
        case (_, .routeChanged(.input)): return .stale(.inputRouteChanged)
        case (_, .startFailed): return .stale(.startFailed)
        case (_, .digitalSilence): return .stale(.digitalSilence)
        case (.fresh, .firstBuffer), (.fresh, .stopped): return self
        }
    }

    /// After a hold stops, only an engine that may serve the next one stays alive.
    public var retainsEngine: Bool {
        switch self {
        case .starting, .fresh: return true
        case .absent, .stale: return false
        }
    }
}

/// One observation per tap. Binding or starting can post a notification of its own.
package enum CaptureObservation: Sendable {
    case bound, receiving, changed
    package enum Event { case buffer, configurationChanged }

    package func resolve(_ event: Event) -> Self {
        switch (self, event) {
        case (.bound, .buffer): return .receiving
        case (.receiving, .configurationChanged): return .changed
        default: return self
        }
    }
}

/// Raw dBFS levels shared by diagnostics and request normalization.
struct AudioLevel: Sendable {
    static let fullScale = 32768.0
    static let silence = -120.0
    let peak: Double
    let rms: Double

    init(_ samples: [Int16]) {
        var maximum = 0.0, sum = 0.0
        for sample in samples {
            let value = Double(sample) / Self.fullScale
            maximum = max(maximum, abs(value))
            sum += value * value
        }
        func db(_ value: Double) -> Double { value > 0 ? max(Self.silence, 20 * log10(value)) : Self.silence }
        peak = db(maximum)
        rms = db(sqrt(sum / Double(max(1, samples.count))))
    }
}

struct LevelNormalizer: Sendable {
    static let whisper = LevelNormalizer(targetRMSDbfs: -20, maxGainDb: 40, peakCeilingDbfs: -1)
    let targetRMSDbfs: Double
    let maxGainDb: Double
    let peakCeilingDbfs: Double

    struct Result: Sendable {
        let samples: [Int16]
        let gainDb: Double
    }

    /// One gain per request. Never attenuate an already hot signal or raise digital silence.
    func normalize(_ samples: [Int16]) -> Result {
        let level = AudioLevel(samples)
        let gainDb = min(maxGainDb, targetRMSDbfs - level.rms, peakCeilingDbfs - level.peak)
        guard level.peak > AudioLevel.silence, gainDb > 0 else { return Result(samples: samples, gainDb: 0) }
        let gain = pow(10, gainDb / 20)
        let ceiling = min(Double(Int16.max), floor(AudioLevel.fullScale * pow(10, peakCeilingDbfs / 20)))
        let boosted = samples.map { sample in
            Int16(max(-ceiling, min(ceiling, (Double(sample) * gain).rounded())))
        }
        return Result(samples: boosted, gainDb: gainDb)
    }
}
