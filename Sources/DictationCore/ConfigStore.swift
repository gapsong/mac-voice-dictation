import Foundation

/// `UserDefaults`-backed store. The whole config is serialized as one JSON blob
/// under a single key, which keeps migrations simple and load/save atomic.
public final class UserDefaultsConfigStore {

    private let defaults: UserDefaults
    private let key: String
    public private(set) var loadFailed = false

    public init(defaults: UserDefaults = .standard, key: String = "AppConfig") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> AppConfig {
        loadFailed = false
        guard let value = defaults.object(forKey: key) else {
            // Record a fresh install's choices now, so a later version never
            // takes it for an install from before a setting existed.
            save(.default)
            return .default
        }
        do {
            guard let data = value as? Data else { throw CocoaError(.coderReadCorrupt) }
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            loadFailed = true
            var safe = AppConfig.default
            safe.keepLocalLog = SavedSettings.unreadable.keepLocalLog
            safe.livePreview = false
            return safe
        }
    }

    public func save(_ config: AppConfig) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        defaults.set(data, forKey: key)
    }
}
