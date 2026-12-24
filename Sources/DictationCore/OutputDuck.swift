import Foundation
import os

/// The default output's main volume as Core Audio reports it (0...1).
public enum OutputVolume: Equatable, Sendable {
    /// No settable main volume (HDMI, some interfaces), or the device is gone.
    case unsupported
    case level(Float32)
}

/// What a hold does to the output volume. During a call the other side's voice plays
/// while the user dictates; lowering it only while the key is held keeps it audible
/// without talking over the dictation. Outside a call nothing is touched.
public enum OutputDuck: Equatable, Sendable {
    case none
    case unsupported
    case duck(from: Float32, to: Float32)

    public static let factor: Float32 = 0.3

    /// `volume` is read only during a call. The target is never above the current level.
    public static func resolve(exposure: InputShape.Exposure, volume: @autoclosure () -> OutputVolume) -> Self {
        switch exposure {
        case .normal: return .none
        case .sharedWithCall: return lowered(volume())
        }
    }

    private static func lowered(_ volume: OutputVolume) -> Self {
        switch volume {
        case .unsupported: return .unsupported
        case .level(let current) where current > 0: return .duck(from: current, to: current * factor)
        case .level: return .none
        }
    }

    /// Hold-log `output_duck` at key-down.
    public var label: String {
        switch self {
        case .none: return "none"
        case .unsupported: return "unsupported"
        case .duck: return "ducked"
        }
    }
}

/// Persisted before the volume changes, cleared after the restore: a crash mid-hold
/// leaves the marker for the next launch.
public struct DuckMarker: Codable, Equatable, Sendable {
    public let deviceUID: String
    public let from: Float32
    public let to: Float32

    public init(deviceUID: String, from: Float32, to: Float32) {
        self.deviceUID = deviceUID
        self.from = from
        self.to = to
    }
}

/// The restore at hold end or launch, always on the marker's device.
public enum OutputRestore: Equatable, Sendable {
    case restore(Float32)
    /// The volume moved since we lowered it: the user's choice wins.
    case keepUserChange
    /// The device is gone or no longer reports a volume.
    case unavailable

    public static let tolerance: Float32 = 0.01

    public static func resolve(_ marker: DuckMarker, current: OutputVolume) -> Self {
        switch current {
        case .level(let volume) where abs(volume - marker.to) <= tolerance: return .restore(marker.from)
        case .level: return .keepUserChange
        case .unsupported: return .unavailable
        }
    }

    var volume: Float32? {
        guard case .restore(let volume) = self else { return nil }
        return volume
    }

    /// Hold-log `output_duck` after the hold.
    public var label: String {
        switch self {
        case .restore: return "restored"
        case .keepUserChange: return "kept_user_change"
        case .unavailable: return "restore_failed"
        }
    }
}

/// Core Audio main volume of output devices, addressed by UID so a restore reaches the
/// device we lowered even after the default output changed (AirPods connected).
public protocol OutputVolumeControl {
    func defaultOutputUID() -> String?
    func volume(uid: String) -> OutputVolume
    func setVolume(_ volume: Float32, uid: String) throws
}

public protocol DuckMarkerStore {
    func load() throws -> DuckMarker?
    func save(_ marker: DuckMarker?) throws
}

/// Executes `OutputDuck` and `OutputRestore`; owns the one active duck.
@MainActor
public final class OutputDucker {
    private let control: OutputVolumeControl
    private let store: DuckMarkerStore
    private var active: DuckMarker?
    private let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "OutputDuck")

    public init(control: OutputVolumeControl, store: DuckMarkerStore) {
        self.control = control
        self.store = store
    }

    /// After the capture started. A duck still active is restored first, so a new one
    /// never starts from an already lowered level.
    public func begin(exposure: InputShape.Exposure) -> OutputDuck {
        _ = end()
        let uid = control.defaultOutputUID()
        let duck = OutputDuck.resolve(exposure: exposure, volume: uid.map { control.volume(uid: $0) } ?? .unsupported)
        guard case .duck(let from, let to) = duck, let uid else { return duck }
        let marker = DuckMarker(deviceUID: uid, from: from, to: to)
        do {
            try store.save(marker)
            active = marker
            try control.setVolume(to, uid: uid)
        } catch {
            log.error("Lowering output volume failed: \(String(describing: error), privacy: .public)")
            _ = end()
            return .unsupported
        }
        return duck
    }

    /// Every hold end: key-up, cancel, app exit. `nil` when nothing was lowered.
    public func end() -> OutputRestore? {
        guard let marker = active else { return nil }
        active = nil
        return restore(marker)
    }

    /// A marker left by a crash gets the same restore rule as a hold end.
    public func restoreAfterLaunch() -> OutputRestore? {
        do {
            return try store.load().map(restore)
        } catch {
            log.error("Reading the output duck marker failed: \(String(describing: error), privacy: .public)")
            return clear(.unavailable)
        }
    }

    private func restore(_ marker: DuckMarker) -> OutputRestore {
        let decision = OutputRestore.resolve(marker, current: control.volume(uid: marker.deviceUID))
        do {
            try decision.volume.map { try control.setVolume($0, uid: marker.deviceUID) }
        } catch {
            log.error("Restoring output volume failed: \(String(describing: error), privacy: .public)")
            return .unavailable // marker kept: the next launch tries again
        }
        return clear(decision)
    }

    private func clear(_ result: OutputRestore) -> OutputRestore {
        do {
            try store.save(nil)
        } catch {
            log.error("Clearing the output duck marker failed: \(String(describing: error), privacy: .public)")
        }
        return result
    }
}

/// One JSON value in `UserDefaults`.
public struct UserDefaultsDuckMarkerStore: DuckMarkerStore {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "OutputDuckMarker") {
        self.defaults = defaults
        self.key = key
    }

    public func load() throws -> DuckMarker? {
        guard let value = defaults.object(forKey: key) else { return nil }
        guard let data = value as? Data else { throw CocoaError(.coderReadCorrupt) }
        return try JSONDecoder().decode(DuckMarker.self, from: data)
    }

    public func save(_ marker: DuckMarker?) throws {
        guard let marker else { return defaults.removeObject(forKey: key) }
        defaults.set(try JSONEncoder().encode(marker), forKey: key)
    }
}
