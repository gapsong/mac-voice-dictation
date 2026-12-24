import Foundation
import Testing
@testable import DictationCore

/// Output devices and the duck marker as Core Audio and `UserDefaults` would hold them.
private final class FakeOutputs: OutputVolumeControl, DuckMarkerStore {
    struct Refused: Error {}
    var volumes: [String: OutputVolume]
    var defaultUID: String?
    var marker: DuckMarker?
    var writable = true

    init(volumes: [String: OutputVolume], defaultUID: String?) {
        self.volumes = volumes
        self.defaultUID = defaultUID
    }

    func defaultOutputUID() -> String? { defaultUID }
    func volume(uid: String) -> OutputVolume { volumes[uid] ?? .unsupported }
    func setVolume(_ volume: Float32, uid: String) throws {
        guard writable, case .level = self.volume(uid: uid) else { throw Refused() }
        volumes[uid] = .level(volume)
    }
    func load() throws -> DuckMarker? { marker }
    func save(_ marker: DuckMarker?) throws { self.marker = marker }
}

private func close(_ lhs: OutputVolume?, _ rhs: OutputVolume?) -> Bool {
    switch (lhs, rhs) {
    case (.level(let a), .level(let b)): return abs(a - b) < 0.000_1
    default: return lhs == rhs
    }
}

struct OutputDuckTests {
    typealias Exposure = InputShape.Exposure

    private static let duckRows: [(Exposure, OutputVolume, OutputDuck)] = [
        (.normal, .level(0.8), .none),                             // no call: never touched
        (.normal, .unsupported, .none),
        (.sharedWithCall, .level(0.8), .duck(from: 0.8, to: 0.24)),
        (.sharedWithCall, .level(1), .duck(from: 1, to: 0.3)),
        (.sharedWithCall, .level(0.01), .duck(from: 0.01, to: 0.003)),
        (.sharedWithCall, .unsupported, .unsupported),             // HDMI: no settable volume
        (.sharedWithCall, .level(0), .none),                       // muted: nothing to lower
        (.sharedWithCall, .level(-0.1), .none),
        (.sharedWithCall, .level(.nan), .none),
    ]

    @Test(arguments: duckRows)
    func duck(exposure: Exposure, volume: OutputVolume, expected: OutputDuck) {
        let duck = OutputDuck.resolve(exposure: exposure, volume: volume)
        switch (duck, expected) {
        case (.duck(let from, let to), .duck(let wantFrom, let wantTo)):
            #expect(from == wantFrom)
            #expect(abs(to - wantTo) < 0.000_1)
            #expect(to < from) // never raise
        default:
            #expect(duck == expected)
        }
    }

    private static let marker = DuckMarker(deviceUID: "A", from: 0.8, to: 0.24)

    private static let restoreRows: [(OutputVolume, OutputRestore)] = [
        (.level(0.24), .restore(0.8)),
        (.level(0.249), .restore(0.8)),     // Core Audio rounding stays ours
        (.level(0.231), .restore(0.8)),
        (.level(0.26), .keepUserChange),
        (.level(0.5), .keepUserChange),
        (.level(0.8), .keepUserChange),     // already back up by hand
        (.level(0), .keepUserChange),       // muted by hand
        (.unsupported, .unavailable),       // device gone
    ]

    @Test(arguments: restoreRows)
    func restore(current: OutputVolume, expected: OutputRestore) {
        #expect(OutputRestore.resolve(Self.marker, current: current) == expected)
    }

    enum Step: CustomTestStringConvertible, Sendable {
        case keyDown(Exposure), keyUp
        /// The user moves the slider of device `uid`.
        case user(String, Float32)
        case switchOutput(String?), unplug(String), writable(Bool)
        /// The app dies mid-hold and starts again.
        case relaunch

        var testDescription: String {
            switch self {
            case .keyDown(let exposure): return "down(\(exposure))"
            case .keyUp: return "up"
            case .user(let uid, let volume): return "user \(uid)=\(volume)"
            case .switchOutput(let uid): return "default→\(uid ?? "nil")"
            case .unplug(let uid): return "unplug \(uid)"
            case .writable(let on): return "writable \(on)"
            case .relaunch: return "relaunch"
            }
        }
    }

    private static let call = Step.keyDown(.sharedWithCall)

    /// Columns: devices (default output A), steps -> log labels, final volumes, marker left.
    private static let scenarios: [([String: OutputVolume], [Step], [String], [String: OutputVolume], Bool)] = [
        (["A": .level(0.8)], [.keyDown(.normal), .keyUp], ["none"], ["A": .level(0.8)], false),
        (["A": .level(0.8)], [call], ["ducked"], ["A": .level(0.24)], true),
        (["A": .unsupported], [call, .keyUp], ["unsupported"], ["A": .unsupported], false),
        (["A": .level(0)], [call, .keyUp], ["none"], ["A": .level(0)], false),
        (["A": .level(0.8)], [call, .keyUp], ["ducked", "restored"], ["A": .level(0.8)], false),
        (["A": .level(0.8)], [call, .user("A", 0.5), .keyUp], ["ducked", "kept_user_change"], ["A": .level(0.5)], false),
        (["A": .level(0.8)], [call, .user("A", 0.245), .keyUp], ["ducked", "restored"], ["A": .level(0.8)], false),
        // AirPods connect mid-hold: the restore goes to the device we lowered.
        (["A": .level(0.8), "B": .level(0.6)], [call, .switchOutput("B"), .keyUp], ["ducked", "restored"],
         ["A": .level(0.8), "B": .level(0.6)], false),
        (["A": .level(0.8), "B": .level(0.6)], [call, .switchOutput("B"), .user("B", 0.24), .keyUp],
         ["ducked", "restored"], ["A": .level(0.8), "B": .level(0.24)], false),
        // Crash mid-hold, then launch.
        (["A": .level(0.8)], [call, .relaunch], ["ducked", "restored"], ["A": .level(0.8)], false),
        (["A": .level(0.8)], [call, .user("A", 0.5), .relaunch], ["ducked", "kept_user_change"],
         ["A": .level(0.5)], false),
        (["A": .level(0.8)], [.relaunch], [], ["A": .level(0.8)], false),
        // A second key-down never lowers an already lowered level.
        (["A": .level(0.8)], [call, call, .keyUp], ["ducked", "ducked", "restored"], ["A": .level(0.8)], false),
        (["A": .level(0.8)], [call, .keyUp, .keyDown(.normal), .keyUp], ["ducked", "restored", "none"],
         ["A": .level(0.8)], false),
        (["A": .level(0.8)], [.keyUp], [], ["A": .level(0.8)], false),
        (["A": .level(0.8)], [.switchOutput(nil), call, .keyUp], ["unsupported"], ["A": .level(0.8)], false),
        (["A": .level(0.8)], [call, .unplug("A"), .keyUp], ["ducked", "restore_failed"], [:], false),
        // Writes refused: no duck; a failed restore keeps the marker for the next launch.
        (["A": .level(0.8)], [.writable(false), call, .keyUp], ["unsupported"], ["A": .level(0.8)], false),
        (["A": .level(0.8)], [call, .writable(false), .keyUp], ["ducked", "restore_failed"], ["A": .level(0.24)], true),
        (["A": .level(0.8)], [call, .writable(false), .keyUp, .writable(true), .relaunch],
         ["ducked", "restore_failed", "restored"], ["A": .level(0.8)], false),
    ]

    @MainActor @Test(arguments: scenarios)
    func scenario(devices: [String: OutputVolume], steps: [Step], labels: [String], volumes: [String: OutputVolume],
                  markerLeft: Bool) {
        let outputs = FakeOutputs(volumes: devices, defaultUID: "A")
        var ducker = OutputDucker(control: outputs, store: outputs)
        var logged: [String] = []
        for step in steps {
            switch step {
            case .keyDown(let exposure): logged.append(ducker.begin(exposure: exposure).label)
            case .keyUp: logged += [ducker.end()?.label].compactMap { $0 }
            case .user(let uid, let volume): outputs.volumes[uid] = .level(volume)
            case .switchOutput(let uid): outputs.defaultUID = uid
            case .unplug(let uid): outputs.volumes[uid] = nil
            case .writable(let on): outputs.writable = on
            case .relaunch:
                ducker = OutputDucker(control: outputs, store: outputs)
                logged += [ducker.restoreAfterLaunch()?.label].compactMap { $0 }
            }
        }
        #expect(logged == labels)
        #expect(Set(outputs.volumes.keys) == Set(volumes.keys))
        for (uid, volume) in volumes { #expect(close(outputs.volumes[uid], volume), "\(uid)") }
        #expect((outputs.marker != nil) == markerLeft)
    }

    @MainActor @Test func markerStore() throws {
        let suite = "OutputDuckTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsDuckMarkerStore(defaults: defaults, key: "marker")
        #expect(try store.load() == nil)
        try store.save(Self.marker)
        #expect(try store.load() == Self.marker)
        try store.save(nil)
        #expect(try store.load() == nil)
        defaults.set("garbage", forKey: "marker")
        #expect(throws: CocoaError.self) { try store.load() }
        // An unreadable marker is cleared, never applied.
        let outputs = FakeOutputs(volumes: ["A": .level(0.24)], defaultUID: "A")
        let ducker = OutputDucker(control: outputs, store: store)
        #expect(ducker.restoreAfterLaunch() == .unavailable)
        #expect(defaults.object(forKey: "marker") == nil)
        #expect(outputs.volumes["A"] == .level(0.24))
    }
}
