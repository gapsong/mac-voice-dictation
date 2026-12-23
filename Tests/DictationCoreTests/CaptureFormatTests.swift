import AVFoundation
import Testing
@testable import DictationCore

struct CaptureFormatTests {
    private static let discrete3 = kAudioChannelLayoutTag_DiscreteInOrder | 3
    private static let discrete9 = kAudioChannelLayoutTag_DiscreteInOrder | 9
    private static let discrete2 = kAudioChannelLayoutTag_DiscreteInOrder | 2
    private static let discrete1 = kAudioChannelLayoutTag_DiscreteInOrder | 1
    private static let unknown3 = kAudioChannelLayoutTag_Unknown | 3
    private static let stereo = kAudioChannelLayoutTag_Stereo
    private static let quad = kAudioChannelLayoutTag_Quadraphonic

    /// The input node's float format, as the tap delivers it.
    enum Source: CustomTestStringConvertible, Sendable {
        case standard(rate: Double, channels: UInt32)
        case layout(AudioChannelLayoutTag)

        var format: AVAudioFormat {
            switch self {
            case .standard(let rate, let channels):
                return AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
            case .layout(let tag):
                return AVAudioFormat(standardFormatWithSampleRate: 48_000,
                                     channelLayout: AVAudioChannelLayout(layoutTag: tag)!)
            }
        }

        var testDescription: String {
            switch self {
            case .standard(let rate, let channels): return "\(channels)ch \(Int(rate)) Hz"
            case .layout(let tag): return String(format: "48 kHz layout 0x%08x", tag)
            }
        }
    }

    /// Which channels carry the 440 Hz sine; the rest stay at exact zero.
    enum Signal: CustomTestStringConvertible, Sendable {
        case all, only(Int)
        func carries(_ channel: Int) -> Bool {
            switch self {
            case .all: return true
            case .only(let index): return index == channel
            }
        }
        var testDescription: String {
            switch self {
            case .all: return "sine on every channel"
            case .only(let index): return "sine on channel \(index) only"
            }
        }
    }

    private static func peak(_ source: Source, _ signal: Signal, amplitude: Float, gainDb: Double) throws -> Int {
        let format = source.format
        let converter = try #require(CaptureConverter(input: format, gainDb: gainDb))
        let frames = AVAudioFrameCount(format.sampleRate / 10)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try #require(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<Int(frames) {
                let phase = Float(frame) * 2 * .pi * 440 / Float(format.sampleRate)
                channels[channel][frame] = signal.carries(channel) ? amplitude * sinf(phase) : 0
            }
        }
        let samples = try #require(converter.convert(buffer))
        #expect(samples.count > Int(frames) / 4)
        return samples.map { abs(Int($0)) }.max() ?? 0
    }

    /// The real `AVAudioConverter` path, no microphone. Built-in mic during a FaceTime
    /// call: three discrete channels, which the implicit mono mix turns into exact zeros.
    private static let conversions: [(Source, Signal, Float, Double, ClosedRange<Int>)] = [
        (.layout(discrete3), .all, 0.5, 0, 16_200...16_500),       // the call shape
        (.layout(discrete3), .only(0), 0.5, 0, 16_200...16_500),
        (.layout(discrete3), .only(2), 0.5, 0, 0...0),             // channel 0 only, by design
        (.layout(discrete9), .all, 0.5, 0, 16_200...16_500),       // own voice processing
        (.layout(discrete2), .all, 0.5, 0, 16_200...16_500),
        (.layout(unknown3), .all, 0.5, 0, 16_200...16_500),
        (.layout(discrete3), .all, 0.000_25, 0, 7...9),             // the quiet call array
        (.layout(discrete3), .all, 0.000_25, CapturePlan.fallbackGainDb, 810...830),
        (.layout(discrete3), .all, 0, CapturePlan.fallbackGainDb, 0...0), // gain never invents signal
        (.standard(rate: 48_000, channels: 1), .all, 0.5, 0, 16_200...16_500),
        (.standard(rate: 44_100, channels: 1), .all, 0.5, 0, 16_200...16_500),
        (.standard(rate: 16_000, channels: 1), .all, 0.5, 0, 16_350...16_400),
        (.standard(rate: 48_000, channels: 1), .all, 0.5, CapturePlan.fallbackGainDb, 32_767...32_768), // clipped
        // Stereo: the implicit mix already kept only the left channel; channel 0 keeps that.
        (.standard(rate: 48_000, channels: 2), .all, 0.5, 0, 16_200...16_500),
        (.standard(rate: 48_000, channels: 2), .only(0), 0.5, 0, 16_200...16_500),
        (.layout(stereo), .only(1), 0.5, 0, 0...0),
        (.layout(quad), .all, 0.5, 0, 16_200...16_500),            // a surround layout mixed to zeros too
    ]

    @Test(arguments: conversions)
    func convert(source: Source, signal: Signal, amplitude: Float, gainDb: Double, peak: ClosedRange<Int>) throws {
        let measured = try Self.peak(source, signal, amplitude: amplitude, gainDb: gainDb)
        #expect(peak.contains(measured), "peak \(measured)")
    }

    private static let picks: [(UInt32, AudioChannelLayoutTag?, ChannelLayout, ChannelPick)] = [
        (1, nil, .none, .all),
        (0, nil, .none, .all),
        (2, nil, .none, .first),
        (3, nil, .none, .first),
        (3, discrete3, .discrete, .first),
        (9, discrete9, .discrete, .first),
        (2, discrete2, .discrete, .first),
        (1, discrete1, .discrete, .all),
        (3, unknown3, .undescribed, .first),
        (2, kAudioChannelLayoutTag_UseChannelDescriptions, .undescribed, .first),
        (2, kAudioChannelLayoutTag_UseChannelBitmap, .undescribed, .first),
        (2, stereo, .named, .first),
        (2, kAudioChannelLayoutTag_StereoHeadphones, .named, .first),
        (1, kAudioChannelLayoutTag_Mono, .named, .all),
        (4, quad, .named, .first),
    ]

    @Test(arguments: picks)
    func pick(channels: UInt32, tag: AudioChannelLayoutTag?, layout: ChannelLayout, expected: ChannelPick) {
        #expect(ChannelLayout(tag: tag) == layout)
        let pick = ChannelPick.resolve(channels: channels)
        #expect(pick == expected)
        #expect(pick.channelMap == (expected == .first ? [0] : nil))
    }

    typealias Mode = CaptureMode
    typealias Exposure = InputShape.Exposure
    private static let gain = CapturePlan.fallbackGainDb

    /// Columns: transport, channels, layout tag, system default, attempt -> exposure, mode, float gain.
    private static let plans: [(InputDevice.Transport, UInt32, AudioChannelLayoutTag?, Bool, CaptureAttempt,
                                Exposure, Mode, Double)] = [
        (.builtIn, 3, discrete3, true, .first, .sharedWithCall, .voiceProcessing, 0), // FaceTime holds VP
        (.builtIn, 3, discrete3, true, .voiceProcessingFailed, .sharedWithCall, .plainFallback, gain),
        (.builtIn, 3, discrete3, true, .silenceRebuild, .sharedWithCall, .plainFallback, gain), // VP gave zeros
        (.builtIn, 9, discrete9, true, .first, .sharedWithCall, .voiceProcessing, 0),
        (.builtIn, 2, discrete2, true, .first, .sharedWithCall, .voiceProcessing, 0),
        (.builtIn, 1, nil, true, .first, .normal, .plain, 0),                       // after the call
        (.builtIn, 1, nil, true, .silenceRebuild, .normal, .plain, 0),
        (.builtIn, 1, nil, true, .voiceProcessingFailed, .normal, .plain, 0),
        (.builtIn, 1, discrete1, true, .first, .normal, .plain, 0),
        (.builtIn, 0, nil, true, .first, .normal, .plain, 0),                       // no channels
        (.builtIn, 0, discrete3, true, .first, .normal, .plain, 0),
        (.builtIn, 3, unknown3, true, .first, .normal, .plain, 0),                  // not the call signature
        (.builtIn, 3, nil, true, .first, .normal, .plain, 0),
        (.builtIn, 2, stereo, true, .first, .normal, .plain, 0),
        (.builtIn, 3, discrete3, false, .first, .sharedWithCall, .plain, 0),        // VP follows the default only
        (.builtIn, 3, discrete3, false, .silenceRebuild, .sharedWithCall, .plain, 0),
        (.bluetooth, 1, nil, true, .first, .normal, .plain, 0),
        (.bluetooth, 3, discrete3, true, .first, .normal, .plain, 0),
        (.usb, 2, nil, true, .first, .normal, .plain, 0),
        (.usb, 3, discrete3, true, .first, .normal, .plain, 0),                     // multi-input interface
        (.usb, 3, discrete3, true, .silenceRebuild, .normal, .plain, 0),
        (.wired, 3, discrete3, true, .first, .normal, .plain, 0),
        (.other, 3, discrete3, true, .first, .normal, .plain, 0),                   // aggregate or virtual
    ]

    @Test(arguments: plans)
    func plan(transport: InputDevice.Transport, channels: UInt32, tag: AudioChannelLayoutTag?, isDefault: Bool,
              attempt: CaptureAttempt, exposure: Exposure, mode: Mode, gainDb: Double) {
        let shape = InputShape(channels: channels, layoutTag: tag, transport: transport, isSystemDefault: isDefault)
        #expect(shape.exposure == exposure)
        #expect(CapturePlan.resolve(shape, attempt: attempt) == CapturePlan(mode: mode, gainDb: gainDb))
    }

    @Test(arguments: [
        (Mode.plain, UInt32(0), nil as CaptureAttempt?), (.plainFallback, 0, nil),
        (.voiceProcessing, 1, .voiceProcessingFailed), // VPIO reports the default output on element 0
    ])
    func mode(mode: Mode, element: UInt32, retry: CaptureAttempt?) {
        #expect(mode.deviceElement == element)
        #expect(mode.retryAfterFailure == retry)
    }

    @Test(arguments: [
        (Mode.plain, "plain"), (.voiceProcessing, "voice_processing"), (.plainFallback, "plain_fallback"),
    ])
    func modeLabel(mode: Mode, label: String) {
        #expect(mode.rawValue == label)
    }

    @Test(arguments: [
        (InputShape(channels: 3, layoutTag: discrete3, transport: .builtIn, isSystemDefault: true), "0x00930003"),
        (InputShape(channels: 1, layoutTag: nil, transport: .builtIn, isSystemDefault: true), nil),
        (InputShape(channels: 3, layoutTag: unknown3, transport: .usb, isSystemDefault: false), "0xffff0003"),
    ])
    func layoutLabel(shape: InputShape, label: String?) {
        #expect(shape.layoutLabel == label)
    }

    private static let quantized: [([Float], Float, [Int16])] = [
        ([], 1, []),
        ([0, 0.5, -0.5, 1, -1], 1, [0, 16_384, -16_384, 32_767, -32_768]),
        ([0.000_015, -0.000_015], 1, [0, 0]),                  // below half an LSB stays an exact zero
        ([0.000_25, -0.000_25], 100, [819, -819]),             // +40 dB in float keeps the resolution
        ([0.02, -0.02, 0], 100, [32_767, -32_768, 0]),          // clipped, never wrapped
    ]

    @Test(arguments: quantized)
    func quantize(samples: [Float], gain: Float, expected: [Int16]) {
        #expect(CaptureConverter.quantize(samples, gain: gain) == expected)
    }
}
