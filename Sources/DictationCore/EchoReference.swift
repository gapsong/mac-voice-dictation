import AVFoundation
import CoreAudio

/// The default output at key-down, as far as music cancellation is concerned. Only the
/// built-in speakers put the played music back into the microphone in a way the server
/// can subtract: headphones keep it out of the mic, and Bluetooth, AirPlay or a display
/// add their own delay and clock drift.
public enum OutputRoute: String, Equatable, Sendable {
    case builtInSpeakers = "built_in_speakers"
    case headphones
    case bluetooth
    case airPlay = "airplay"
    case usb
    case display
    case other

    /// `kAudioDevicePropertyDataSource` values of the built-in output.
    public static let internalSpeaker: UInt32 = 0x6973_706B // 'ispk'
    public static let headphoneJack: UInt32 = 0x6864_706E   // 'hdpn'

    /// `transport` is `kAudioDevicePropertyTransportType`; `dataSource` is the output
    /// scope's `kAudioDevicePropertyDataSource`, `nil` if the device has none.
    public init(transport: UInt32, dataSource: UInt32?) {
        switch (transport, dataSource) {
        case (kAudioDeviceTransportTypeBuiltIn, Self.internalSpeaker): self = .builtInSpeakers
        case (kAudioDeviceTransportTypeBuiltIn, Self.headphoneJack): self = .headphones
        case (kAudioDeviceTransportTypeBluetooth, _), (kAudioDeviceTransportTypeBluetoothLE, _): self = .bluetooth
        case (kAudioDeviceTransportTypeAirPlay, _): self = .airPlay
        case (kAudioDeviceTransportTypeUSB, _): self = .usb
        case (kAudioDeviceTransportTypeHDMI, _), (kAudioDeviceTransportTypeDisplayPort, _): self = .display
        default: self = .other
        }
    }
}

/// Whether this macOS has Core Audio process taps (14.2 and later).
public enum SystemAudioTapSupport: Equatable, Sendable {
    case available
    case tooOld
}

/// The "System Audio Recording" grant. macOS has no public check; the glue reads the
/// private TCC preflight when it exists and reports `.unknown` otherwise.
public enum SystemAudioPermission: Equatable, Sendable {
    case granted, denied, notDetermined, unknown

    /// `TCCAccessPreflight` result: 0 granted, 1 denied, 2 not determined.
    public init(preflight: Int?) {
        switch preflight {
        case 0: self = .granted
        case 1: self = .denied
        case 2: self = .notDetermined
        default: self = .unknown
        }
    }
}

/// What the key-down decision reads from the system, only when the setting is on.
public struct EchoEnvironment: Equatable, Sendable {
    public let output: OutputRoute
    public let system: SystemAudioTapSupport
    public let permission: SystemAudioPermission

    public init(output: OutputRoute, system: SystemAudioTapSupport, permission: SystemAudioPermission) {
        self.output = output
        self.system = system
        self.permission = permission
    }
}

/// Key-down decision: record the Mac's own output next to the microphone or not. Decided
/// once per hold; a route change mid-hold never starts, stops or rebuilds the capture.
public enum EchoReferencePlan: Equatable, Sendable {
    case off(Reason)
    case capture

    public enum Reason: String, Equatable, Sendable {
        case disabled
        case unsupportedOutput = "unsupported_output"
        case unsupportedOS = "unsupported_os"
        case permissionDenied = "permission_denied"
    }

    /// With the setting off nothing is read: no device query, no permission check.
    public static func resolve(enabled: Bool, environment: @autoclosure () -> EchoEnvironment) -> Self {
        switch enabled {
        case false: return .off(.disabled)
        case true: return resolve(environment())
        }
    }

    /// A permission that is not yet determined still captures: macOS asks on the first
    /// tap, and a denied tap only delivers zeros, which the server reports as silent.
    static func resolve(_ environment: EchoEnvironment) -> Self {
        switch (environment.output, environment.system, environment.permission) {
        case (.headphones, _, _), (.bluetooth, _, _), (.airPlay, _, _), (.usb, _, _), (.display, _, _), (.other, _, _):
            return .off(.unsupportedOutput)
        case (.builtInSpeakers, .tooOld, _): return .off(.unsupportedOS)
        case (.builtInSpeakers, .available, .denied): return .off(.permissionDenied)
        case (.builtInSpeakers, .available, .granted), (.builtInSpeakers, .available, .notDetermined),
             (.builtInSpeakers, .available, .unknown):
            return .capture
        }
    }
}

/// The system output a hold recorded: 16 kHz mono Int16 like the microphone, and the
/// host time of its first sample in nanoseconds.
public struct ReferenceTrack: Equatable, Sendable {
    public let samples: [Int16]
    public let startNanos: UInt64?

    public init(samples: [Int16], startNanos: UInt64?) {
        self.samples = samples
        self.startNanos = startNanos
    }
}

/// What the reference capture produced by key-up.
public enum EchoReferenceCapture: Equatable, Sendable {
    case off(EchoReferencePlan.Reason)
    /// The tap could not be created or started; a short code for the hold log.
    case failed(String)
    case captured(ReferenceTrack)
}

/// Key-up decision: a mono request as today, or the microphone plus the aligned
/// reference as a second channel. Never fails the hold.
public enum EchoUpload: Equatable, Sendable {
    case mono(label: String)
    /// Channel 1, exactly as long as the microphone capture.
    case withReference([Int16])

    public static let capturedLabel = "captured"

    public static func resolve(_ capture: EchoReferenceCapture, micStartNanos: UInt64?, micCount: Int) -> Self {
        switch (capture, micStartNanos) {
        case (.off(let reason), _): return .mono(label: reason.rawValue)
        case (.failed(let code), _): return .mono(label: "failed:" + code)
        case (.captured(let track), _) where track.samples.isEmpty: return .mono(label: "failed:no_samples")
        case (.captured(let track), .some(let mic)):
            guard let start = track.startNanos else { return .mono(label: "failed:no_reference_time") }
            let offset = EchoAlignment.offset(referenceStartNanos: start, micStartNanos: mic)
            guard EchoAlignment.overlaps(offset: offset, referenceCount: track.samples.count, micCount: micCount) else {
                return .mono(label: "failed:no_overlap")
            }
            return .withReference(EchoAlignment.align(track.samples, offset: offset, micCount: micCount))
        case (.captured, .none): return .mono(label: "failed:no_mic_time")
        }
    }

    /// Channel 1 of the final request, if any.
    public var reference: [Int16]? {
        guard case .withReference(let samples) = self else { return nil }
        return samples
    }

    /// Hold-log `echo_reference` before the server answers.
    public var label: String {
        switch self {
        case .mono(let label): return label
        case .withReference: return Self.capturedLabel
        }
    }
}

/// The reference side of one final request. `capture` ends the system-output tap; it
/// started at key-up and is awaited only after "Transcribing..." shows.
public struct EchoReferenceInput: Sendable {
    public let micStartNanos: UInt64?
    public let capture: @Sendable () async -> EchoReferenceCapture

    public init(micStartNanos: UInt64?, capture: @escaping @Sendable () async -> EchoReferenceCapture) {
        self.micStartNanos = micStartNanos
        self.capture = capture
    }

    func upload(micCount: Int) async -> EchoUpload {
        EchoUpload.resolve(await capture(), micStartNanos: micStartNanos, micCount: micCount)
    }
}

/// Places the reference on the microphone's timeline: sample `i` of the result was
/// played at the host time microphone sample `i` was recorded. The server searches the
/// remaining acoustic delay itself (0 to 500 ms).
public enum EchoAlignment {
    /// Where the reference's first sample falls in microphone samples: positive when the
    /// reference started later than the microphone.
    public static func offset(referenceStartNanos: UInt64, micStartNanos: UInt64,
                              sampleRate: Double = Double(WavEncoder.defaultSampleRate)) -> Int {
        let difference = referenceStartNanos >= micStartNanos
            ? Double(referenceStartNanos - micStartNanos) : -Double(micStartNanos - referenceStartNanos)
        return Int((difference * sampleRate / 1_000_000_000).rounded())
    }

    public static func overlaps(offset: Int, referenceCount: Int, micCount: Int) -> Bool {
        offset < micCount && offset + referenceCount > 0
    }

    /// Zeros before a late start and after an early end; a lead before the microphone
    /// and a tail after it are cut.
    public static func align(_ reference: [Int16], offset: Int, micCount: Int) -> [Int16] {
        var aligned = [Int16](repeating: 0, count: max(0, micCount))
        let first = max(0, offset)
        let end = min(micCount, offset + reference.count)
        guard first < end else { return aligned }
        for index in first..<end { aligned[index] = reference[index - offset] }
        return aligned
    }
}

/// Mixes the tap's channels to one. `AVAudioConverter`'s own mix to mono keeps only the
/// left channel of stereo, and music is often panned, so the reference averages them.
public enum EchoMix {
    /// `sample(frame, channel)` reads interleaved and planar buffers alike.
    public static func mono(frames: Int, channels: Int, sample: (Int, Int) -> Float) -> [Float] {
        guard channels > 0 else { return [] }
        let scale = 1 / Float(channels)
        return (0..<max(0, frames)).map { frame in
            (0..<channels).reduce(Float(0)) { $0 + sample(frame, $1) } * scale
        }
    }
}

/// Resamples the mixed reference to 16 kHz Int16 with the microphone's converter.
public final class ReferenceConverter {
    private let format: AVAudioFormat
    private let converter: CaptureConverter

    public init?(sampleRate: Double) {
        guard sampleRate > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 1, interleaved: false),
              let converter = CaptureConverter(input: format, gainDb: 0) else { return nil }
        self.format = format
        self.converter = converter
    }

    /// One block of mono samples at the tap's rate. `nil` if the converter yields nothing.
    public func convert(_ mono: [Float]) -> [Int16]? {
        guard !mono.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(mono.count)),
              let channel = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(mono.count)
        for (index, value) in mono.enumerated() { channel[0][index] = value }
        return converter.convert(buffer)
    }
}
