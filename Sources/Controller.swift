import Foundation
import Darwin

// Помощник сам измеряет температуру и проверяет допустимые настройки.
final class Controller {
    let fans: FanController
    let power: PowerManager
    private let read: () -> SensorReading
    private let now: () -> Double
    private let thermal: () -> ProcessInfo.ThermalState

    init(fans: FanController = FanController(), power: PowerManager = PowerManager(),
         read: @escaping () -> SensorReading = Sensors().read,
         now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         thermal: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) {
        self.fans = fans
        self.power = power
        self.read = read
        self.now = now
        self.thermal = thermal
    }

    var policy = ThermalPolicy()
    private var powerVerified = false
    var lastPowerCheck = -100.0
    var abnormalSince: Double?

    func reset() throws {
        policy = ThermalPolicy()
        powerVerified = false
        abnormalSince = nil
        var issue: Error?
        do { try fans.apply(fraction: nil) } catch { issue = error }
        do { try power.setLimited(false) } catch { issue = error }
        if let issue { throw issue }
    }

    func apply(_ request: Request) throws -> ControlState {
        let config = request.config
        guard !request.pause, !request.stop, config.needsControl else {
            try reset()
            return ControlState()
        }
        guard Config.limits.contains(config.threshold) else { throw Failure("Недопустимый порог температуры.") }
        guard Config.manualRange.contains(config.manualPercent) else {
            throw Failure("Скорость вентиляторов должна быть от 0 до 100 %.")
        }
        guard !config.needsFans || !request.conflict else { throw Failure(conflictWarning) }
        let sample = read()
        guard let peak = sample.controlPeak else {
            throw Failure("Нет связи с датчиками температуры. Управление приостановлено.")
        }
        if config.needsFans && !sample.canControlFans {
            throw Failure("Управление обдувом недоступно. Проверьте датчики и параметры вентиляторов.")
        }
        if config.needsPower && !powerVerified {
            _ = try power.readModes()
            powerVerified = true
        }
        let now = now()
        let decision = policy.update(config, peak: peak, time: now, thermal: thermal())
        if decision.fraction != nil {
            if fans.isControlling && sample.fans.contains(where: {
                ($0.rpm ?? 0) < max(400, 0.6 * ($0.target ?? 0))
            }) {
                if now - (abnormalSince ?? now) > 10 {
                    throw Failure("Обороты ниже заданных. Проверьте вентиляторы.")
                }
                if abnormalSince == nil { abnormalSince = now }
            } else { abnormalSince = nil }
        } else { abnormalSince = nil }

        try fans.apply(fraction: decision.fraction, expectedCount: sample.fanCount)
        if decision.limit != power.isLimited || (decision.limit && now - lastPowerCheck > 15) {
            try power.setLimited(decision.limit)
            lastPowerCheck = now
        }
        let boosted = config.profile == .manual && (decision.fraction ?? 0) > config.manualFraction
        return ControlState(triggered: decision.triggered, limited: power.isLimited,
                            forced: fans.isControlling, manualBoost: boosted)
    }
}

