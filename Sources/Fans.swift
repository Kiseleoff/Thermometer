import Foundation

// Тесты подставляют имитацию контроллера и не открывают устройство.
protocol FanRegisters: AnyObject {
    func info(_ key: String) -> (type: String, size: Int, attributes: UInt8)?
    func number(_ key: String) -> Double?
    func call(_ command: UInt8, key: String, size: Int, index: UInt32, bytes: [UInt8]) -> [UInt8]?
}
extension SMC: FanRegisters {}

private enum FanFailure: LocalizedError {
    case permission, unsupported, busy, system, lost, restore, fraction
    var errorDescription: String? {
        switch self {
        case .permission: return "Для управления вентиляторами нужны права администратора."
        case .unsupported: return "Не удалось подтвердить поддержку управления вентиляторами на этом Mac."
        case .busy: return "Вентиляторами уже управляет другая программа. Выберите в ней автоматический режим."
        case .system: return "Система взяла управление вентиляторами на себя."
        case .lost: return "Другая программа изменила обороты. Управление остановлено."
        case .restore: return "Не удалось подтвердить возврат вентиляторов в автоматический режим."
        case .fraction: return "Задана недопустимая скорость вентилятора."
        }
    }
}

/// Вызывается на одной последовательной очереди помощника.
final class FanController {
    private struct Channel: Equatable {
        let modeKey: String
        let low: Double
        let high: Double
    }

    private let connect: () throws -> FanRegisters
    private var device: FanRegisters?
    // Для возврата в автоматику используем именно те ключи, которыми завладели.
    private var channels = [Channel]()
    // До подтверждения записи допустимы обе цели - старая и новая.
    // После подтверждения сохраняем одну, чтобы замечать чужие изменения.
    private var owned = [Int: [Double]]()
    var isControlling: Bool { !owned.isEmpty }

    init() {
        connect = {
            #if arch(arm64)
            guard geteuid() == 0 else { throw FanFailure.permission }
            guard let smc = SMC() else { throw FanFailure.unsupported }
            return smc
            #else
            throw FanFailure.unsupported
            #endif
        }
    }

    init(testing registers: FanRegisters) { connect = { registers } }

    deinit { try? restore() }

    /// Общая для приложения и помощника проверка. Ничего не записывает.
    /// Режим 1 возможен у уже работающего помощника. Право управления
    /// проверяется отдельно перед каждой записью.
    static func supports(_ registers: FanRegisters) -> Bool {
        (try? inspect(registers)) != nil
    }

    private static func inspect(_ smc: FanRegisters) throws -> [Channel] {
        #if !arch(arm64)
        if smc is SMC { throw FanFailure.unsupported }
        #endif
        guard let spec = smc.info("FNum"), spec.type == "ui8", spec.size == 1,
              let count = smc.number("FNum").flatMap(Int.init(exactly:)), (1...2).contains(count)
        else { throw FanFailure.unsupported }

        var result = [Channel]()
        for i in 0..<count {
            let prefix = "F\(i)"
            // Прошивки различаются регистром буквы M. Не угадываем, если
            // обнаружены оба ключа или схема неодинакова для разных каналов.
            let modes = ["md", "Md"].filter { smc.info(prefix + $0) != nil }
            guard modes.count == 1, let suffix = modes.first,
                  result.first?.modeKey.hasSuffix(suffix) != false,
                  let mode = smc.info(prefix + suffix), mode.type == "ui8", mode.size == 1,
                  mode.attributes & 0x40 != 0, let current = smc.number(prefix + suffix),
                  let target = smc.info(prefix + "Tg"), target.type == "flt", target.size == 4,
                  target.attributes & 0x40 != 0,
                  let goal = smc.number(prefix + "Tg"), (0...20000).contains(goal),
                  ["Ac", "Mn", "Mx"].allSatisfy({ field in
                      guard let info = smc.info(prefix + field) else { return false }
                      return info.type == "flt" && info.size == 4
                  }),
                  let rpm = smc.number(prefix + "Ac"), (0...20000).contains(rpm),
                  let low = smc.number(prefix + "Mn"), let high = smc.number(prefix + "Mx"),
                  low >= 500, high > low, high <= 10000 else { throw FanFailure.unsupported }
            // Не пытаемся вывести контроллер из системного режима 3.
            guard current == 0 || current == 1 else { throw FanFailure.system }
            result.append(Channel(modeKey: prefix + suffix, low: low, high: high))
        }
        return result
    }

    func apply(fraction: Double?, expectedCount: Int? = nil) throws {
        guard let fraction else { return try restore() }
        do {
            guard (0.0...1.0).contains(fraction) else { throw FanFailure.fraction }
            let smc = try device ?? connect()
            device = smc
            let detected = try Self.inspect(smc)
            if let expectedCount, expectedCount != detected.count {
                throw FanFailure.unsupported
            }
            guard !isControlling || (channels == detected && owned.count == detected.count)
            else { throw FanFailure.restore }
            channels = detected

            // Проверяем занятость всех каналов до первой записи.
            let goals = try channels.enumerated().map { i, channel -> Double in
                try verify(i, smc)
                let low = channel.low, high = channel.high
                return min(high, max(low, (low + fraction * (high - low)).rounded()))
            }
            // Переключаем все каналы, только затем меняем целевые обороты.
            // Прошивка обновляет ключи асинхронно. Каждую команду отправляем
            // один раз, ждём только подтверждение, без повторного захвата.
            var fresh = Set<Int>()
            for i in goals.indices where owned[i] == nil {
                try verify(i, smc)
                let key = channels[i].modeKey
                guard smc.call(6, key: key, size: 1, index: 0, bytes: [1]) != nil else {
                    let detail = (smc as? SMC)?.writeDiagnostic ?? ""
                    if smc.number(key) == 1 { owned[i] = [] }
                    throw Failure("Отклонено переключение вентилятора \(i+1) (\(key), \(detail)).")
                }
                fresh.insert(i)
                owned[i] = []
            }
            for i in fresh.sorted() {
                let key = channels[i].modeKey
                guard awaitValue(key, on: smc, goal: 1, tolerance: 0) != nil else {
                    let observed = smc.number(key).map { String($0) } ?? "нет ответа"
                    throw Failure("Не подтверждён ручной режим вентилятора \(i+1) (\(key) = \(observed)).")
                }
            }
            for (i, goal) in goals.enumerated() {
                let md = channels[i].modeKey, tg = "F\(i)Tg"
                if fresh.contains(i) {
                    guard smc.number("FNum") == Double(channels.count), smc.number(md) == 1,
                          let old = smc.number(tg), (0...20000).contains(old) else { throw FanFailure.system }
                    owned[i] = [old]
                } else {
                    try verify(i, smc)
                    if let previous = owned[i]?.first,
                       abs(goal - previous) <= 1 || (fraction > 0 && fraction < 1 && abs(goal - previous) < 25) {
                        continue
                    }
                }
                owned[i]?.append(goal)
                let bytes = withUnsafeBytes(of: Float(goal).bitPattern.littleEndian) { Array($0) }
                guard smc.call(6, key: tg, size: 4, index: 0, bytes: bytes) != nil else {
                    let detail = (smc as? SMC)?.writeDiagnostic ?? ""
                    throw Failure("Отклонена скорость вентилятора \(i+1) (\(tg), \(detail)).")
                }
            }
            for (i, goal) in goals.enumerated() where (owned[i]?.count ?? 0) > 1 {
                let key = "F\(i)Tg"
                guard let actual = awaitValue(key, on: smc, goal: goal, tolerance: 1),
                      smc.number(channels[i].modeKey) == 1 else {
                    let observed = smc.number(key).map { String($0) } ?? "нет ответа"
                    let mode = smc.number(channels[i].modeKey).map { String($0) } ?? "?"
                    throw Failure("Вентилятор \(i+1) не подтвердил \(Int(goal)) об/мин (\(key) = \(observed), режим \(mode)).")
                }
                owned[i] = [actual]
            }
        } catch {
            try restore()
            throw error
        }
    }

    private func awaitValue(_ key: String, on smc: FanRegisters, goal: Double, tolerance: Double) -> Double? {
        for delay: useconds_t in [0, 10000, 20000, 40000, 80000, 120000, 200000, 250000] {
            if delay > 0 && smc is SMC { usleep(delay) }
            if let value = smc.number(key), abs(value - goal) <= tolerance { return value }
        }
        return nil
    }

    private func verify(_ i: Int, _ smc: FanRegisters) throws {
        guard smc.number("FNum") == Double(channels.count), let mode = smc.number(channels[i].modeKey),
              let target = smc.number("F\(i)Tg"), (0...20000).contains(target) else {
            throw FanFailure.unsupported
        }
        if let expected = owned[i] {
            guard mode == 1 else { throw FanFailure.system }
            guard expected.contains(where: { abs($0 - target) <= 1 }) else { throw FanFailure.lost }
        } else {
            guard mode != 1 else { throw FanFailure.busy }
            guard mode == 0 else { throw FanFailure.system }
        }
    }

    private func restore() throws {
        guard let smc = device else { return }
        var changed = false
        // Ошибка одного канала не должна помешать возврату второго.
        // Пока автоматический режим не подтверждён, сохраняем канал для повтора.
        for attempt in 0..<3 where isControlling {
            if attempt > 0 && smc is SMC { usleep(100_000) }
            for (i, expected) in owned {
                let key = channels[i].modeKey
                guard let mode = smc.number(key) else { continue }
                if mode != 1 {
                    if mode == 0 || mode == 3 { owned[i] = nil }
                    continue
                }
                if expected.count == 1, let target = smc.number("F\(i)Tg"),
                   !expected.contains(where: { abs($0 - target) <= 1 }) {
                    owned[i] = nil
                    changed = true
                    continue
                }
                // В автоматике ненулевая цель штатна. Меняем только режим.
                _ = smc.call(6, key: key, size: 1, index: 0, bytes: [0])
                if let mode = smc.number(key), mode == 0 || mode == 3 { owned[i] = nil }
            }
        }
        guard !isControlling else { throw FanFailure.restore }
        device = nil
        channels.removeAll()
        if changed { throw FanFailure.lost }
    }
}
