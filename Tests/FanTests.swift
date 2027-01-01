import Foundation

final class FakeFanRegisters: FanRegisters {
    var values: [String: Double] = [
        "FNum": 2, "F0md": 0, "F1md": 0, "F0Tg": 1800, "F1Tg": 2000,
        "F0Mn": 1350, "F1Mn": 1350, "F0Mx": 5349, "F1Mx": 5777
    ]
    var writes: [String] = []
    var reject: String?
    var ignore: String?

    func info(_ key: String) -> (type: String, size: Int, attributes: UInt8)? {
        guard values[key] != nil else { return nil }
        if key == "FNum" { return ("ui8", 1, 128) }
        if key.hasSuffix("md") { return ("ui8", 1, 208) }
        return ("flt", 4, key.hasSuffix("Tg") ? 212 : 132)
    }

    func number(_ key: String) -> Double? { values[key] }

    func call(_ command: UInt8, key: String, size: Int, index: UInt32, bytes: [UInt8]) -> [UInt8]? {
        precondition(command == 6 && index == 0 && size == bytes.count)
        let value: Double
        switch key {
        case "F0md", "F1md":
            precondition(size == 1 && bytes[0] <= 1)
            value = Double(bytes[0])
        case "F0Tg", "F1Tg":
            precondition(size == 4 && values[String(key.prefix(2)) + "md"] == 1)
            value = Double(Float(bitPattern: bytes.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
        default:
            preconditionFailure("Запись за пределами разрешённых ключей")
        }
        writes.append(key)
        if key == reject { return nil }
        if key != ignore { values[key] = value }
        return [UInt8](repeating: 0, count: 80)
    }
}

func runFanTests() throws {
    func expectFailure(_ action: () throws -> Void) {
        do { try action() } catch {
            precondition((error as? LocalizedError)?.errorDescription?.isEmpty == false)
            return
        }
        preconditionFailure("Ожидался отказ контроллера")
    }

    let io = FakeFanRegisters()
    let control = FanController(testing: io)
    try control.apply(fraction: nil)
    for invalid in [Double.nan, .infinity, -0.5, 1.1] {
        expectFailure { try control.apply(fraction: invalid) }
    }
    for mode in [1.0, 3.0, 2.0] {
        io.values["F1md"] = mode
        expectFailure { try control.apply(fraction: 0.5) }
        try control.apply(fraction: nil)
        precondition(io.values["F1md"] == mode)
    }
    precondition(!control.isControlling && io.writes.isEmpty)
    io.values["F1md"] = 0

    try control.apply(fraction: 0)
    precondition(control.isControlling && io.values["F0Tg"] == 1350 && io.values["F1Tg"] == 1350)
    try control.apply(fraction: 0.5)
    precondition(io.values["F0Tg"] == 3350 && io.values["F1Tg"] == 3564)
    let before = io.writes.count
    try control.apply(fraction: 0.501)
    precondition(io.writes.count == before)
    try control.apply(fraction: 1)
    precondition(io.values["F0Tg"] == 5349 && io.values["F1Tg"] == 5777)
    try control.apply(fraction: nil)
    precondition(!control.isControlling && io.values["F0md"] == 0 && io.values["F1md"] == 0)
    precondition(io.values["F0Tg"] == 5349 && io.values["F1Tg"] == 5777)

    // Ошибка второй записи и ложное подтверждение должны вернуть оба канала.
    for key in ["F1md", "F1Tg"] {
        for ignore in [false, true] {
            let fake = FakeFanRegisters()
            let other = FanController(testing: fake)
            if ignore { fake.ignore = key } else { fake.reject = key }
            expectFailure { try other.apply(fraction: 1) }
            precondition(!other.isControlling && fake.values["F0md"] == 0 && fake.values["F1md"] == 0)
        }
    }

    try control.apply(fraction: 1)
    io.values["F0Tg"] = 3000
    io.writes.removeAll()
    expectFailure { try control.apply(fraction: 0.75) }
    precondition(io.values["F0md"] == 1 && io.values["F1md"] == 0 && !control.isControlling)
    precondition(io.writes == ["F1md"])

    io.values["F0md"] = 0
    try control.apply(fraction: 0.5)
    io.values["F1md"] = 3
    expectFailure { try control.apply(fraction: 1) }
    precondition(io.values["F0md"] == 0 && io.values["F1md"] == 3 && !control.isControlling)

    io.values["F1md"] = 0
    try control.apply(fraction: 0.5)
    io.reject = "F0md"
    expectFailure { try control.apply(fraction: nil) }
    precondition(control.isControlling && io.values["F1md"] == 0)
    io.reject = nil
    try control.apply(fraction: nil)
    precondition(!control.isControlling && io.values["F0md"] == 0)
}
