import Testing
@testable import DictationCore

struct AudioInputTests {
    private static let bindings: [(UInt32?, UInt32?, Bool, CaptureBinding)] = [
        (nil, 1, false, .recreate(1)),
        (1, 1, false, .reuse(1)),
        (1, 2, false, .recreate(2)),
        (2, 1, false, .recreate(1)),
        (2, 2, true, .recreate(2)),
        (2, nil, true, .unavailable), // unplugged during a hold
        (1, 0, false, .unavailable),  // kAudioObjectUnknown
        (nil, nil, false, .unavailable),
        (0, 1, false, .recreate(1)),
    ]

    @Test(arguments: bindings)
    func binding(last: UInt32?, current: UInt32?, changed: Bool, expected: CaptureBinding) {
        let result = CaptureBinding.resolve(lastDeviceID: last, currentDefaultID: current,
                                            configurationChanged: changed)
        #expect(result == expected)
    }

    private static let silence = [Int16](repeating: 0, count: 126)
    private static let atTarget = [Int16(16384)] + [Int16](repeating: 0, count: 24) // RMS = 0.1
    private static let levels: [(LevelNormalizer, [Int16], [Int16], Double)] = [
        (.whisper, [], [], 0),
        (.whisper, [0, 0], [0, 0], 0),
        (.whisper, [-46], [-3277], 37.054),
        (.whisper, [46, -46], [3277, -3277], 37.054),
        (.whisper, [1, 0, -1], [100, 0, -100], 40),
        (.whisper, [-1000, 500] + silence, [-29204, 14602] + silence, 29.309),
        (.whisper, [.min, .max], [.min, .max], 0),
        (.whisper, [.min] + silence, [.min] + silence, 0),
        (.whisper, [5000, -5000], [5000, -5000], 0),
        (.whisper, atTarget, atTarget, 0),
        (.init(targetRMSDbfs: -20, maxGainDb: 6, peakCeilingDbfs: -1), [100], [200], 6),
    ]

    @Test(arguments: levels)
    func normalize(normalizer: LevelNormalizer, input: [Int16], expected: [Int16], gainDb: Double) {
        let result = normalizer.normalize(input)
        #expect(result.samples == expected)
        #expect(result.gainDb.isFinite)
        #expect(abs(result.gainDb - gainDb) < 0.001)
    }
}
