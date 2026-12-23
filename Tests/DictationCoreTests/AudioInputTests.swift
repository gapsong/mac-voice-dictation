import CoreAudio
import Testing
@testable import DictationCore

/// Compact PCM for readable test names: exact zeros, -60 dBFS room noise, or raw samples.
enum PCM: CustomTestStringConvertible, ExpressibleByArrayLiteral, Sendable {
    case zeros(Int), quiet(Int), raw([Int16])
    indirect case then(PCM, PCM)

    init(arrayLiteral samples: Int16...) { self = .raw(samples) }

    var samples: [Int16] {
        switch self {
        case .zeros(let count): return [Int16](repeating: 0, count: count)
        case .quiet(let count): return (0..<count).map { Int16($0 % 2 == 0 ? 33 : -33) }
        case .raw(let samples): return samples
        case .then(let first, let second): return first.samples + second.samples
        }
    }

    var testDescription: String {
        switch self {
        case .zeros(let count): return "\(count) zeros"
        case .quiet(let count): return "\(count) quiet"
        case .raw(let samples): return "\(samples)"
        case .then(let first, let second): return "\(first.testDescription) + \(second.testDescription)"
        }
    }
}

struct AudioInputTests {
    private static let bindings: [(EngineFreshness, UInt32?, CaptureBinding, String)] = [
        (.absent, 1, .recreate(1), "new"),
        (.fresh(1), 2, .recreate(2), "device_changed"),
        (.fresh(2), 1, .recreate(1), "device_changed"),
        (.fresh(2), 2, .reuse(2), "reused"),
        (.stale(.outputRouteChanged), 2, .recreate(2), "output_route_changed"), // AirPods put on while idle
        (.stale(.inputRouteChanged), 2, .recreate(2), "input_route_changed"),
        (.stale(.configurationChanged), 2, .recreate(2), "configuration_changed"),
        (.stale(.digitalSilence), 2, .recreate(2), "digital_silence"),
        (.stale(.voiceProcessing), 2, .recreate(2), "voice_processing"), // the hold during a call
        (.starting(2), 2, .recreate(2), "no_buffer"),
        (.fresh(2), nil, .unavailable, "none"), // unplugged during a hold
        (.fresh(1), 0, .unavailable, "none"),   // kAudioObjectUnknown
        (.absent, nil, .unavailable, "none"),
    ]

    @Test(arguments: bindings)
    func binding(engine: EngineFreshness, device: UInt32?, expected: CaptureBinding, label: String) {
        let result = CaptureBinding.resolve(engine: engine, device: device)
        #expect(result == expected)
        #expect(result.engineLabel(engine) == label)
    }

    typealias Freshness = EngineFreshness.Event

    /// Every row starts with no engine; the last column is the next key-down on device 1.
    private static let freshness: [([Freshness], EngineFreshness, CaptureBinding)] = [
        ([.routeChanged(.output)], .absent, .recreate(1)),
        ([.binding(1), .firstBuffer, .stopped], .fresh(1), .reuse(1)),
        // PR #24: binding the unit and starting the engine post configuration changes of
        // their own. Rebuilding for those would make every hold pay for a new engine.
        ([.binding(1), .configurationChanged, .configurationChanged, .firstBuffer, .stopped], .fresh(1), .reuse(1)),
        // AirPods put on or taken off while idle: the default output (or input) switches.
        ([.binding(1), .firstBuffer, .stopped, .routeChanged(.output)], .stale(.outputRouteChanged), .recreate(1)),
        ([.binding(1), .firstBuffer, .stopped, .routeChanged(.input)], .stale(.inputRouteChanged), .recreate(1)),
        ([.binding(1), .firstBuffer, .stopped, .configurationChanged], .stale(.configurationChanged), .recreate(1)),
        ([.binding(1), .firstBuffer, .configurationChanged, .stopped], .stale(.configurationChanged), .recreate(1)),
        // We never change system defaults, so a route change in our own window is foreign.
        ([.binding(1), .routeChanged(.output), .firstBuffer, .stopped], .stale(.outputRouteChanged), .recreate(1)),
        ([.binding(1), .stopped], .stale(.noBuffer), .recreate(1)),
        ([.binding(1), .stopped, .configurationChanged], .stale(.noBuffer), .recreate(1)),
        ([.binding(1), .startFailed], .stale(.startFailed), .recreate(1)),
        ([.binding(1), .firstBuffer, .digitalSilence, .stopped], .stale(.digitalSilence), .recreate(1)),
        // Switching back and forth keeps the first reason; a rebuild starts a new window.
        ([.binding(1), .firstBuffer, .stopped, .routeChanged(.output), .routeChanged(.input), .routeChanged(.output)],
         .stale(.outputRouteChanged), .recreate(1)),
        ([.binding(1), .firstBuffer, .stopped, .routeChanged(.output), .binding(1), .configurationChanged, .firstBuffer,
          .stopped], .fresh(1), .reuse(1)),
        ([.binding(2), .firstBuffer, .stopped], .fresh(2), .recreate(1)),
        // A voice-processing engine is never reused; the next hold builds a new one and,
        // once the call has ended, runs it plain again.
        ([.binding(1), .mode(.voiceProcessing), .firstBuffer, .stopped], .stale(.voiceProcessing), .recreate(1)),
        ([.binding(1), .mode(.voiceProcessing), .configurationChanged, .firstBuffer, .configurationChanged, .stopped],
         .stale(.voiceProcessing), .recreate(1)),
        ([.binding(1), .mode(.voiceProcessing), .stopped, .binding(1), .mode(.plain), .firstBuffer, .stopped],
         .fresh(1), .reuse(1)),
        ([.binding(1), .mode(.plain), .firstBuffer, .stopped], .fresh(1), .reuse(1)),
        ([.binding(1), .mode(.plainFallback), .firstBuffer, .stopped], .fresh(1), .reuse(1)),
        ([.binding(1), .firstBuffer, .mode(.voiceProcessing), .stopped], .stale(.voiceProcessing), .recreate(1)),
        ([.binding(1), .mode(.voiceProcessing), .startFailed, .binding(1), .mode(.plainFallback), .firstBuffer,
          .stopped], .fresh(1), .reuse(1)),
    ]

    @Test(arguments: freshness)
    func freshness(events: [Freshness], expected: EngineFreshness, next: CaptureBinding) {
        let result = events.reduce(EngineFreshness.absent) { $0.resolve($1) }
        #expect(result == expected)
        #expect(CaptureBinding.resolve(engine: result, device: 1) == next)
    }

    @Test(arguments: [
        (CaptureBinding.reuse(2), CaptureBinding.recreate(2) as CaptureBinding?),
        (.recreate(2), nil), (.unavailable, nil),
    ])
    func startFailure(binding: CaptureBinding, retry: CaptureBinding?) {
        #expect(binding.retryAfterStartFailure == retry)
    }

    @Test(arguments: [
        (CaptureBinding.reuse(2), CaptureMode.voiceProcessing, CaptureBinding.recreate(2) as CaptureBinding?),
        (.reuse(2), .plain, nil), (.reuse(2), .plainFallback, nil),
        (.recreate(2), .voiceProcessing, nil), (.recreate(2), .plain, nil),
        (.unavailable, .voiceProcessing, nil),
    ])
    func hosting(binding: CaptureBinding, mode: CaptureMode, fresh: CaptureBinding?) {
        #expect(binding.hosting(mode) == fresh)
    }

    /// Stopping releases every engine the next hold would not reuse, so a voice-processing
    /// unit cannot keep the built-in mic in its quiet call mode.
    @Test(arguments: [
        (EngineFreshness.absent, false), (.starting(1), true), (.fresh(1), true),
        (.stale(.voiceProcessing), false), (.stale(.configurationChanged), false), (.stale(.noBuffer), false),
    ])
    func retainsEngine(state: EngineFreshness, retained: Bool) {
        #expect(state.retainsEngine == retained)
    }

    @Test(arguments: [
        (InputPolicy.Choice.device(1, .systemDefault), CaptureRoute(transport: .builtIn, isSystemDefault: true)
            as CaptureRoute?),
        (.device(1, .bluetoothAvoided), CaptureRoute(transport: .builtIn, isSystemDefault: false)),
        (.device(2, .onlyBluetooth), CaptureRoute(transport: .bluetooth, isSystemDefault: true)),
        (.device(9, .systemDefault), CaptureRoute(transport: .other, isSystemDefault: true)), // not listed yet
        (.unavailable, nil),
    ])
    func route(choice: InputPolicy.Choice, expected: CaptureRoute?) {
        let inputs = [InputDevice(id: 1, transport: .builtIn), InputDevice(id: 2, transport: .bluetooth)]
        #expect(choice.route(in: inputs) == expected)
    }

    typealias Event = CaptureObservation.Event

    @Test(arguments: [
        ([Event.configurationChanged], false),
        ([.configurationChanged, .buffer], false),
        ([.buffer, .buffer], false),
        ([.buffer, .configurationChanged], true),
        ([.configurationChanged, .buffer, .configurationChanged, .buffer], true),
    ])
    func observation(events: [Event], changed: Bool) {
        let result = events.reduce(CaptureObservation.bound) { $0.resolve($1) }
        #expect((result == .changed) == changed)
    }

    enum Step: CustomTestStringConvertible, Sendable {
        case buffer(PCM), restarted
        var event: DigitalSilence.Event {
            switch self {
            case .buffer(let pcm): return .samples(pcm.samples)
            case .restarted: return .restarted
            }
        }
        var testDescription: String {
            switch self {
            case .buffer(let pcm): return pcm.testDescription
            case .restarted: return "restarted"
            }
        }
    }

    private static let window = DigitalSilence.window

    /// Rows start from the capture device's transport; the last column counts rebuilds
    /// the capture would start within this hold. The live guard never ends a hold.
    private static let silences: [(InputDevice.Transport, [Step], DigitalSilence, Int)] = [
        (.builtIn, [.buffer(.zeros(window))], .restart, 1),                                      // restart once
        (.builtIn, [.buffer(.zeros(window)), .restarted, .buffer(.quiet(window))], .signal, 1), // then audio
        (.builtIn, [.buffer(.zeros(window)), .restarted, .buffer(.zeros(window))], .silent, 1), // zeros persist
        // Rebuilt, zeros again, then speech: no second rebuild; the release verdict decides.
        (.builtIn, [.buffer(.zeros(window)), .restarted, .buffer(.zeros(window)), .buffer(.quiet(window))], .silent, 1),
        (.usb, [.buffer(.zeros(window)), .buffer(.zeros(window)), .restarted, .buffer(.zeros(window - 1)),
                .buffer(.raw([0]))], .silent, 1),
        // Hands-free Bluetooth warms up with zeros: never rebuild mid-hold.
        (.bluetooth, [.buffer(.zeros(2 * window))], .silent, 0),
        (.bluetooth, [.buffer(.zeros(2 * window)), .buffer(.quiet(window))], .silent, 0),
        (.bluetooth, [.buffer(.then(.zeros(window - 1), .quiet(window)))], .signal, 0),
        (.other, [.buffer(.zeros(window))], .restart, 1),
        (.builtIn, [.buffer(.quiet(window))], .signal, 0),                            // real quiet audio must not trigger
        (.builtIn, [.buffer(.then(.zeros(window - 1), .raw([1])))], .signal, 0),     // one LSB of dither is a live mic
        (.builtIn, [.buffer(.raw([])), .buffer(.raw([])), .buffer(.raw([]))],
         .listening(zeros: 0, rebuilds: .one), 0),                                    // empty buffers
        (.builtIn, [.buffer(.zeros(2000))], .listening(zeros: 2000, rebuilds: .one), 0), // very short hold
        (.wired, [.buffer(.zeros(1365)), .buffer(.zeros(1365)), .buffer(.zeros(1269))],
         .listening(zeros: window - 1, rebuilds: .one), 0),
        (.builtIn, [.buffer(.zeros(2000)), .buffer(.then(.zeros(2000), .quiet(window)))], .restart, 1),
        (.builtIn, [.buffer(.quiet(window)), .buffer(.zeros(2 * window))], .signal, 0), // audio first, then a pause
        (.builtIn, [.restarted, .buffer(.zeros(window))], .restart, 1),               // a stray restart costs nothing
        (.builtIn, [.buffer(.zeros(window)), .buffer(.quiet(window)), .restarted, .restarted, .buffer(.zeros(window))],
         .silent, 1),
    ]

    @Test(arguments: silences)
    func silence(transport: InputDevice.Transport, steps: [Step], expected: DigitalSilence, rebuilds: Int) {
        var state = DigitalSilence.start(for: transport), count = 0
        for step in steps {
            let next = state.resolve(step.event)
            if next == .restart, state != .restart { count += 1 }
            state = next
        }
        #expect(state == expected)
        #expect(count == rebuilds)
    }

    private static let builtIn = kAudioDeviceTransportTypeBuiltIn, usb = kAudioDeviceTransportTypeUSB
    private static let airPods = kAudioDeviceTransportTypeBluetooth, le = kAudioDeviceTransportTypeBluetoothLE
    private static let virtual = kAudioDeviceTransportTypeVirtual, thunderbolt = kAudioDeviceTransportTypeThunderbolt
    private static let inputs: [(InputPolicy, UInt32?, [(UInt32, UInt32)], InputPolicy.Choice, InputDevice.Transport?)] = [
        (.avoidBluetooth, 1, [(1, builtIn)], .device(1, .systemDefault), .builtIn),
        (.avoidBluetooth, 2, [(1, builtIn), (2, airPods)], .device(1, .bluetoothAvoided), .builtIn),
        (.avoidBluetooth, 2, [(1, builtIn), (2, airPods), (3, usb)], .device(3, .bluetoothAvoided), .usb),
        (.avoidBluetooth, 2, [(2, airPods)], .device(2, .onlyBluetooth), .bluetooth),
        (.systemDefault, 2, [(1, builtIn), (2, airPods), (3, usb)], .device(2, .systemDefault), .bluetooth),
        (.avoidBluetooth, 0, [(1, builtIn)], .unavailable, nil),
        (.avoidBluetooth, nil, [(1, builtIn), (2, airPods)], .unavailable, nil),
        (.avoidBluetooth, 2, [(2, le), (1, builtIn)], .device(1, .bluetoothAvoided), .builtIn),
        (.avoidBluetooth, 2, [(2, airPods), (4, virtual), (1, builtIn), (5, thunderbolt)], .device(5, .bluetoothAvoided), .wired),
        (.avoidBluetooth, 2, [(2, airPods), (4, virtual)], .device(2, .onlyBluetooth), .bluetooth),
        (.avoidBluetooth, 3, [(3, usb), (1, builtIn), (2, airPods)], .device(3, .systemDefault), .usb),
        (.avoidBluetooth, 4, [(4, virtual), (1, builtIn)], .device(4, .systemDefault), .other),
        (.avoidBluetooth, 9, [(1, builtIn)], .device(9, .systemDefault), .other), // default not listed yet
        // The device list changes mid-session: USB headset unplugged, then replugged.
        (.avoidBluetooth, 2, [(2, airPods), (3, usb), (1, builtIn)], .device(3, .bluetoothAvoided), .usb),
        (.avoidBluetooth, 2, [(2, airPods), (1, builtIn)], .device(1, .bluetoothAvoided), .builtIn),
        (.avoidBluetooth, 2, [(2, airPods), (6, usb), (1, builtIn)], .device(6, .bluetoothAvoided), .usb),
    ]

    @Test(arguments: inputs)
    func input(policy: InputPolicy, defaultID: UInt32?, devices: [(UInt32, UInt32)], expected: InputPolicy.Choice,
               transport: InputDevice.Transport?) {
        let inputs = devices.map { InputDevice(id: $0.0, transport: .init(coreAudio: $0.1)) }
        let choice = policy.resolve(defaultID: defaultID, inputs: inputs)
        #expect(choice == expected)
        #expect(choice.transport(in: inputs) == transport)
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
