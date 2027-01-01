import Foundation

// Тесты не создают домен UserDefaults и не меняют настройки программы.
final class MemoryPreferences: PreferenceStore {
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

func runPreferencesTests() throws {
    let store = MemoryPreferences()
    let preferences = Preferences(store)
    precondition(preferences.load() == Config() && store.values.isEmpty)

    store.values = ["threshold": 71, "action": "slow"]
    let legacy = Config(threshold: 71, action: .slow)
    precondition(preferences.load() == legacy && store.values.count == 2)
    for profile in Profile.allCases {
        for action in HeatAction.allCases {
            for threshold in [50, 80, 95] {
                for enabled in [false, true] {
                    let config = Config(profile: profile, enabled: enabled, threshold: threshold, action: action)
                    preferences.saveConfirmed(config)
                    precondition(Preferences(store).load() == config)
                }
            }
        }
    }

    store.values = ["profile": "manual", "enabled": true, "threshold": 81, "action": "slow"]
    let fallback = Config(enabled: true, threshold: 81, action: .slow)
    precondition(preferences.load() == fallback)
    for invalid: Any in [-1, 101, "75", 25.5, NSNumber(value: true)] {
        store.values["manualPercent"] = invalid
        precondition(preferences.load() == fallback)
    }
    for percent in [0, 1, 43, 100] {
        let selected = Config(profile: .manual, enabled: true, threshold: 81, action: .slow, manualPercent: percent)
        preferences.saveConfirmed(selected)
        precondition(Preferences(store).load() == selected)
        preferences.saveConfirmed(Config(profile: .manual, manualPercent: 101))
        precondition(preferences.load() == selected)
    }
    let active = Config(profile: .quiet, enabled: true, threshold: 73, action: .both)
    preferences.saveConfirmed(active)
    preferences.saveThreshold(96)
    preferences.saveConfirmed(Config(profile: .maximum, threshold: 0))
    precondition(preferences.load() == active)
    preferences.saveAction(.cool)
    preferences.saveThreshold(84)
    precondition(preferences.load() == Config(profile: .quiet, enabled: true, threshold: 84, action: .cool))
    preferences.saveConfirmed(legacy)
    precondition(preferences.load() == legacy && !preferences.load().needsControl)

    store.values = ["threshold": 999, "action": "bad", "profile": "bad", "enabled": true]
    precondition(preferences.load() == Config())
    store.values = ["threshold": 80, "action": "bad", "enabled": true]
    precondition(preferences.load() == Config())
    store.values = ["threshold": 49, "action": "cool", "enabled": true]
    precondition(preferences.load() == Config(action: .cool))
    store.values = ["threshold": 80, "action": "slow", "enabled": "true"]
    precondition(preferences.load() == Config(action: .slow))
}
