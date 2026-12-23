import AVFoundation

/// The channel layout of a capture format: part of the call signature.
public enum ChannelLayout: Equatable, Sendable {
    /// No layout: the standard mono or stereo formats.
    case none
    /// `kAudioChannelLayoutTag_DiscreteInOrder`: raw channels without speaker roles,
    /// e.g. the built-in mic array while another app runs voice processing.
    case discrete
    /// Unknown, or described only by channel descriptions or a bitmap.
    case undescribed
    /// A speaker layout such as stereo.
    case named

    static let discreteFamily = kAudioChannelLayoutTag_DiscreteInOrder >> 16
    static let undescribedFamilies: Set<AudioChannelLayoutTag> = [
        kAudioChannelLayoutTag_UseChannelDescriptions >> 16,
        kAudioChannelLayoutTag_UseChannelBitmap >> 16,
        kAudioChannelLayoutTag_Unknown >> 16,
    ]

    public init(tag: AudioChannelLayoutTag?) {
        switch tag.map({ $0 >> 16 }) {
        case .none: self = .none
        case .some(Self.discreteFamily): self = .discrete
        case .some(let family) where Self.undescribedFamilies.contains(family): self = .undescribed
        case .some: self = .named
        }
    }
}

/// Which input channels feed the mono capture. `AVAudioConverter`'s implicit mix to mono
/// keeps only the left channel of stereo, and turns discrete, undescribed or surround
/// layouts into an all-zero matrix: success, no error, exact zeros. So every
/// multi-channel input reads channel 0 explicitly, which is what stereo already got.
public enum ChannelPick: Equatable, Sendable {
    /// Mono passes through.
    case all
    /// Only channel 0.
    case first

    public static func resolve(channels: UInt32) -> Self {
        switch channels {
        case 0...1: return .all
        default: return .first
        }
    }

    /// `AVAudioConverter.channelMap` for a mono output; `nil` keeps the converter's mix.
    public var channelMap: [NSNumber]? {
        switch self {
        case .all: return nil
        case .first: return [0]
        }
    }
}

/// The input as `AVAudioEngine` offers it at key-down, before any voice processing.
public struct InputShape: Equatable, Sendable {
    public let channels: UInt32
    public let layoutTag: AudioChannelLayoutTag?
    public let transport: InputDevice.Transport
    public let isSystemDefault: Bool

    public init(channels: UInt32, layoutTag: AudioChannelLayoutTag?, transport: InputDevice.Transport,
                isSystemDefault: Bool) {
        self.channels = channels
        self.layoutTag = layoutTag
        self.transport = transport
        self.isSystemDefault = isSystemDefault
    }

    public init(format: AVAudioFormat, route: CaptureRoute) {
        self.init(channels: format.channelCount, layoutTag: format.channelLayout?.layoutTag,
                  transport: route.transport, isSystemDefault: route.isSystemDefault)
    }

    public enum Exposure: Equatable, Sendable {
        case normal
        /// Another process runs voice processing (a FaceTime or Zoom call): macOS shows the
        /// built-in mic to everyone else as a raw multi-channel array about 50 dB quieter.
        case sharedWithCall

        public static let callMessage = "Microphone is in use by a call (FaceTime/Zoom). Try again or use another mic."

        /// What a hold made only of exact zeros tells the user.
        public var silenceMessage: String {
            switch self {
            case .normal: return DigitalSilence.userMessage
            case .sharedWithCall: return Self.callMessage
            }
        }
    }

    public var exposure: Exposure {
        switch (transport, ChannelLayout(tag: layoutTag), channels) {
        case (.builtIn, .discrete, 2...): return .sharedWithCall
        default: return .normal
        }
    }

    /// Hold-log form of the layout tag, e.g. `0x00930003` for three discrete channels.
    public var layoutLabel: String? { layoutTag.map { String(format: "0x%08x", $0) } }
}

/// What the capture device is to the policy: its transport and whether it is the default.
public struct CaptureRoute: Equatable, Sendable {
    public let transport: InputDevice.Transport
    public let isSystemDefault: Bool

    public init(transport: InputDevice.Transport, isSystemDefault: Bool) {
        self.transport = transport
        self.isSystemDefault = isSystemDefault
    }
}

public enum CaptureMode: String, Equatable, Sendable {
    case plain
    /// Our own voice processing on a fresh engine: bypass off and AGC on restore the level.
    case voiceProcessing = "voice_processing"
    /// Plain channel 0 with a fixed float gain, after voice processing failed during a call.
    case plainFallback = "plain_fallback"

    /// The AUHAL element whose `CurrentDevice` is the bound input. With voice processing,
    /// element 0 reports the default output device instead.
    public var deviceElement: UInt32 {
        switch self {
        case .voiceProcessing: return 1
        case .plain, .plainFallback: return 0
        }
    }

    /// A failed voice-processing start gets one plain attempt on a new engine, never a loop.
    public var retryAfterFailure: CaptureAttempt? {
        switch self {
        case .voiceProcessing: return .voiceProcessingFailed
        case .plain, .plainFallback: return nil
        }
    }
}

public enum CaptureAttempt: Equatable, Sendable {
    case first
    case voiceProcessingFailed
    /// The once-per-hold rebuild after a first window of exact zeros.
    case silenceRebuild
}

public struct CapturePlan: Equatable, Sendable {
    public let mode: CaptureMode
    /// Applied in float before the Int16 conversion.
    public let gainDb: Double

    /// The quiet raw array sits about 50 dB below the normal level (-72 vs -23 dBFS RMS).
    /// 40 dB brings it back near the normal range without clipping loud speech; request
    /// normalization does the rest, as for any capture.
    public static let fallbackGainDb = 40.0

    public init(mode: CaptureMode, gainDb: Double) {
        self.mode = mode
        self.gainDb = gainDb
    }

    /// Voice processing follows the system default input, so it is used only there.
    public static func resolve(_ shape: InputShape, attempt: CaptureAttempt) -> Self {
        switch (shape.exposure, shape.isSystemDefault, attempt) {
        case (.sharedWithCall, true, .first): return .init(mode: .voiceProcessing, gainDb: 0)
        case (.sharedWithCall, true, .voiceProcessingFailed), (.sharedWithCall, true, .silenceRebuild):
            return .init(mode: .plainFallback, gainDb: fallbackGainDb)
        case (.sharedWithCall, false, _), (.normal, _, _): return .init(mode: .plain, gainDb: 0)
        }
    }
}

/// Converts tap buffers to the 16 kHz mono Int16 PCM the server expects. The converter
/// produces float, so a fallback gain is applied before quantization.
public final class CaptureConverter {
    public static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(WavEncoder.defaultSampleRate),
        channels: 1, interleaved: false
    )!

    public let pick: ChannelPick
    private let converter: AVAudioConverter
    private let gain: Float

    public init?(input: AVAudioFormat, gainDb: Double) {
        guard let converter = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        pick = ChannelPick.resolve(channels: input.channelCount)
        if let map = pick.channelMap { converter.channelMap = map }
        self.converter = converter
        gain = Float(pow(10, gainDb / 20))
    }

    /// One tap buffer. `nil` if the converter fails or yields no frames.
    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, statusOut in
            guard !fed else {
                statusOut.pointee = .noDataNow
                return nil
            }
            fed = true
            statusOut.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, let channel = output.floatChannelData, output.frameLength > 0 else {
            return nil
        }
        return withExtendedLifetime(output) {
            Self.quantize(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)), gain: gain)
        }
    }

    /// Float to Int16 like Core Audio (1.0 = 32768), clipped to the Int16 range.
    static func quantize<C: Collection>(_ samples: C, gain: Float) -> [Int16] where C.Element == Float {
        samples.map { Int16(max(-32768, min(32767, ($0 * gain * 32768).rounded()))) }
    }
}
