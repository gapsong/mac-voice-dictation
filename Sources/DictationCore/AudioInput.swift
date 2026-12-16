import Foundation

public enum CaptureBinding: Equatable, Sendable {
    case unavailable
    case reuse(UInt32)
    case recreate(UInt32)

    /// Every start rebinds and reads the format again. Notifications are diagnostic only.
    public static func resolve(lastDeviceID: UInt32?, currentDefaultID: UInt32?,
                               configurationChanged _: Bool = false) -> Self {
        guard let id = currentDefaultID, id != 0 else { return .unavailable }
        return lastDeviceID == id ? .reuse(id) : .recreate(id)
    }

    /// A failed start on a reused graph gets one fresh attempt, never a loop.
    package var retryAfterStartFailure: Self? {
        guard case .reuse(let id) = self else { return nil }
        return .recreate(id)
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
