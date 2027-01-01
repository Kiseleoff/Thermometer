import Foundation

enum Profile: String, CaseIterable, Codable {
    case auto, quiet, standard, maximum, manual
    var name: String {
        switch self {
        case .auto: "Авто"
        case .quiet: "Тихий"
        case .standard: "Стандартный"
        case .maximum: "Максимум"
        case .manual: "Вручную"
        }
    }
    var symbol: String {
        switch self {
        case .auto: "arrow.triangle.2.circlepath"
        case .quiet: "speaker.wave.1"
        case .standard: "fanblades"
        case .maximum: "wind"
        case .manual: "slider.horizontal.3"
        }
    }
    var info: String {
        switch self {
        case .auto: "Обороты регулирует macOS."
        case .quiet: "При небольшой нагрузке вентиляторы работают тише."
        case .standard: "При нагреве обороты растут быстрее, чем в тихом режиме."
        case .maximum: "Максимальные обороты для каждого вентилятора."
        case .manual: "При сильном нагреве обороты автоматически увеличатся."
        }
    }
}

enum HeatAction: String, Codable, CaseIterable {
    case cool, slow, both
    var name: String {
        switch self {
        case .cool: "Усилить обдув"
        case .slow: "Снизить мощность"
        case .both: "Оба действия"
        }
    }
}

struct Config: Codable, Equatable {
    var profile: Profile = .auto
    var enabled = false
    var threshold = 80
    var action: HeatAction = .both
    var manualPercent: Int = 50
    var manualFraction: Double { Double(manualPercent) / 100 }
    var needsFans: Bool { profile != .auto || (enabled && action != .slow) }
    var needsPower: Bool { enabled && action != .cool }
    var needsControl: Bool { profile != .auto || enabled }
    static let limits = 50...95
    static let manualRange = 0...100
}

/// Возможности зависят от показаний и доступных органов управления,
/// а не от серийного номера или списка идентификаторов компьютеров.
struct MacControls: Equatable {
    let fans: Bool
    let power: Bool

    init(_ reading: SensorReading?, powerSupported: Bool) {
        fans = reading?.canControlFans == true
        power = powerSupported && reading?.controlPeak != nil
    }

    var available: Bool { fans || power }

    var actions: [HeatAction] {
        switch (fans, power) {
        case (true, true): return HeatAction.allCases
        case (true, false): return [.cool]
        case (false, true): return [.slow]
        case (false, false): return []
        }
    }

    func permits(_ config: Config) -> Bool {
        (!config.needsFans || fans) && (!config.needsPower || power)
    }
}

struct Request: Codable {
    var config: Config
    var pause = false
    var stop = false
    var conflict = false
}

struct ControlState: Codable, Equatable {
    var triggered = false
    var limited = false
    var forced = false
    var message: String?
    var manualBoost = false
}

struct Decision: Equatable {
    var fraction: Double?
    var limit = false
    var triggered = false
}

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct ThermalPolicy {
    private var active = false
    private var coolSince: Double?
    private var previous: Config?
    private var lastFraction: Double?
    private var lastTime: Double?

    mutating func update(_ config: Config, peak: Double, time: Double,
                         thermal: ProcessInfo.ThermalState = .nominal) -> Decision {
        if !config.enabled || previous?.threshold != config.threshold {
            active = false
            coolSince = nil
        }
        if config.enabled {
            if peak >= Double(config.threshold) {
                active = true
                coolSince = nil
            } else if active && peak <= Double(config.threshold - 5) {
                if let since = coolSince {
                    if time - since >= 20 { active = false; coolSince = nil }
                } else { coolSince = time }
            } else { coolSince = nil }
        }

        // Для тихого и стандартного режимов выбираем долю рабочего диапазона
        // каждого вентилятора. На холодном чипе допускаем штатную остановку.
        var fraction: Double?
        switch config.profile {
        case .auto: break
        case .maximum: fraction = 1
        // Процент от рабочего диапазона каждого вентилятора. Ноль задаёт
        // аппаратный минимум. Защита от нагрева применяется после выбора.
        case .manual: fraction = config.manualFraction
        case .quiet, .standard:
            let quiet = config.profile == .quiet
            let start: Double = quiet ? 48 : 40
            let prior = previous?.profile == config.profile ? lastFraction : nil
            if peak >= start - (prior == nil ? 0 : 4) {
                let ramp = max(0, min(1, (peak - start) / ((quiet ? 85 : 79) - start)))
                let target = quiet ? ramp * ramp : 0.12 + 0.88 * ramp
                let seconds = max(0, min(5, time - (lastTime ?? time)))
                // Быстрый разгон, плавное замедление без скачков вслед за датчиком.
                fraction = max(target, (prior ?? 0) - 0.045 * seconds)
            }
        }
        if active && config.action != .slow { fraction = 1 }
        if config.needsFans && (fraction != nil || config.profile != .auto) {
            if thermal == .fair { fraction = max(0.65, fraction ?? 0) }
            if thermal == .serious || thermal == .critical || peak >= 85 { fraction = 1 }
        }
        previous = config
        lastFraction = fraction
        lastTime = time
        return Decision(fraction: fraction, limit: active && config.action != .cool, triggered: active)
    }
}

extension SensorReading {
    var peak: Double? { [cpu, gpu].compactMap { $0 }.max() }
}

func hardwareString(_ name: String) -> String {
    var length = 0
    guard sysctlbyname(name, nil, &length, nil, 0) == 0, (1...256).contains(length) else { return "" }
    var bytes = [CChar](repeating: 0, count: length)
    guard sysctlbyname(name, &bytes, &length, nil, 0) == 0 else { return "" }
    return String(cString: bytes)
}

let conflictWarning = "Вентиляторами управляет другая программа. Верните в ней режим «Авто» и закройте её."
