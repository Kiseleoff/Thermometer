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
        case .unsupported: return "Не удалось проверить параметры двух вентиляторов."
        case .busy: return "Вентиляторами уже управляет другая программа. Выберите в ней автоматический режим."
        case .system: return "Система взяла управление вентиляторами на себя."
        case .lost: return "Другая программа изменила обороты. Управление остановлено."
        case .restore: return "Не удалось подтвердить возврат вентиляторов в автоматический режим."
        case .fraction: return "Задана недопустимая скорость вентилятора."
        }
    }
}

/// Вызывается на одной последовательной очереди помощника. Поддерживается
/// проверенная на M5 схема с двумя ключами режима F0md и F1md.
final class FanController {
    private let connect: () throws -> FanRegisters
    private var device: FanRegisters?
    // До подтверждения записи допустимы обе цели - старая и новая.
    // После подтверждения сохраняем одну, чтобы замечать чужие изменения.
    private var owned = [Int: [Double]]()
    var isControlling: Bool { !owned.isEmpty }

    init() {
        connect = {
            guard geteuid() == 0 else { throw FanFailure.permission }
            guard let smc = SMC() else { throw FanFailure.unsupported }
            return smc
        }
    }

    init(testing registers: FanRegisters) { connect = { registers } }

    deinit { try? restore() }

    func apply(fraction: Double?) throws {
        guard let fraction else { return try restore() }
        do {
            guard (0.0...1.0).contains(fraction) else { throw FanFailure.fraction }
            guard !isControlling || owned.count == 2 else { throw FanFailure.restore }
            let smc = try device ?? connect()
            device = smc
            guard smc.info("FNum")?.type == "ui8", smc.number("FNum") == 2 else {
                throw FanFailure.unsupported
            }

            // Проверяем оба канала до первой записи, в том числе занятость второго.
            let goals = try (0...1).map { i -> Double in
                let prefix = "F\(i)"
                guard let mode = smc.info(prefix + "md"), mode.type == "ui8", mode.size == 1,
                      let target = smc.info(prefix + "Tg"), target.type == "flt", target.size == 4,
                      mode.attributes & 0x40 != 0, target.attributes & 0x40 != 0,
                      smc.info(prefix + "Mn")?.type == "flt", smc.info(prefix + "Mx")?.type == "flt",
                      let low = smc.number(prefix + "Mn"), let high = smc.number(prefix + "Mx"),
                      low >= 500, high > low, high <= 10000 else { throw FanFailure.unsupported }
                try verify(i, smc)
                return min(high, max(low, (low + fraction * (high - low)).rounded()))
            }
            // Переключаем оба канала, только затем меняем целевые обороты.
            // Прошивка обновляет ключи асинхронно. Каждую команду отправляем
            // один раз, ждём только подтверждение, без повторного захвата.
            var fresh = Set<Int>()
            for i in goals.indices where owned[i] == nil {
                try verify(i, smc)
                let key = "F\(i)md"
                guard smc.call(6, key: key, size: 1, index: 0, bytes: [1]) != nil else {
                    let detail = (smc as? SMC)?.writeDiagnostic ?? ""
                    if smc.number(key) == 1 { owned[i] = [] }
                    throw Failure("Отклонено переключение вентилятора \(i+1) (\(key), \(detail)).")
                }
                fresh.insert(i)
                owned[i] = []
            }
            for i in fresh.sorted() {
                let key = "F\(i)md"
                guard awaitValue(key, on: smc, goal: 1, tolerance: 0) != nil else {
                    let observed = smc.number(key).map { String(Int($0)) } ?? "нет ответа"
                    throw Failure("Не подтверждён ручной режим вентилятора \(i+1) (\(key) = \(observed)).")
                }
            }
            for (i, goal) in goals.enumerated() {
                let md = "F\(i)md", tg = "F\(i)Tg"
                if fresh.contains(i) {
                    guard smc.number(md) == 1, let old = smc.number(tg) else { throw FanFailure.system }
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
                      smc.number("F\(i)md") == 1 else {
                    let observed = smc.number(key).map { String(Int($0)) } ?? "нет ответа"
                    let mode = smc.number("F\(i)md").map { String(Int($0)) } ?? "?"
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
        guard let mode = smc.number("F\(i)md"), let target = smc.number("F\(i)Tg") else {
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
                let key = "F\(i)md"
                if let mode = smc.number(key), mode != 1 {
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
        if changed { throw FanFailure.lost }
    }
}
