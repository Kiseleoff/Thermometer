import Foundation

protocol PreferenceStore {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: PreferenceStore {}

/// Настройки выбора пользователя. Состояние оборудования, разрешения и
/// срабатывание правила относятся только к текущему сеансу.
struct Preferences {
    private let store: PreferenceStore

    init(_ store: PreferenceStore = UserDefaults.standard) { self.store = store }

    func load() -> Config {
        var config = Config()
        // Ключи threshold и action использовались и до сохранения режимов.
        let threshold = store.object(forKey: "threshold") as? Int
        let action = (store.object(forKey: "action") as? String).flatMap(HeatAction.init(rawValue:))
        if let threshold, Config.limits.contains(threshold) { config.threshold = threshold }
        if let action { config.action = action }
        if let raw = store.object(forKey: "profile") as? String, let profile = Profile(rawValue: raw) {
            config.profile = profile
        }
        // UserDefaults может представить логическое значение как число 0 или 1.
        if let number = store.object(forKey: "manualPercent") as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(), let percent = number as? Int,
           Config.manualRange.contains(percent) {
            config.manualPercent = percent
        } else if config.profile == .manual {
            config.profile = .auto
        }
        // Незнакомое действие или испорченный порог не должны включать другое правило.
        if action != nil, threshold == config.threshold {
            config.enabled = (store.object(forKey: "enabled") as? Bool) == true
        }
        return config
    }

    func saveThreshold(_ value: Int) {
        guard Config.limits.contains(value) else { return }
        store.set(value, forKey: "threshold")
    }

    func saveAction(_ value: HeatAction) {
        store.set(value.rawValue, forKey: "action")
    }

    func saveConfirmed(_ config: Config) {
        guard Config.limits.contains(config.threshold), Config.manualRange.contains(config.manualPercent) else { return }
        saveThreshold(config.threshold)
        saveAction(config.action)
        store.set(config.manualPercent, forKey: "manualPercent")
        store.set(config.profile.rawValue, forKey: "profile")
        store.set(config.enabled, forKey: "enabled")
    }
}
