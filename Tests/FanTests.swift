import Foundation

final class FakeFanRegisters: FanRegisters {
    var values: [String: Double] = [
        "FNum": 2, "F0md": 0, "F1md": 0, "F0Tg": 1800, "F1Tg": 2000,
        "F0Mn": 1350, "F1Mn": 1350, "F0Mx": 5349, "F1Mx": 5777,
        "F0Ac": 1780, "F1Ac": 2000
    ]
    var overrides: [String: (type: String, size: Int, attributes: UInt8)] = [:]
    var writes: [String] = []
    var reject: String?
    var ignore: String?

    init(count: Int = 2, suffix: String = "md") {
        values["FNum"] = Double(count)
        if count == 1 { values = values.filter { !$0.key.hasPrefix("F1") } }
        if suffix == "Md" {
            for i in 0..<count { values["F\(i)Md"] = values.removeValue(forKey: "F\(i)md") }
        }
    }

    func info(_ key: String) -> (type: String, size: Int, attributes: UInt8)? {
        guard values[key] != nil else { return nil }
        if let override = overrides[key] { return override }
        if key == "FNum" { return ("ui8", 1, 128) }
        if key.hasSuffix("md") || key.hasSuffix("Md") { return ("ui8", 1, 208) }
        return ("flt", 4, key.hasSuffix("Tg") ? 212 : 132)
    }

    func number(_ key: String) -> Double? { values[key] }

    func call(_ command: UInt8, key: String, size: Int, index: UInt32, bytes: [UInt8]) -> [UInt8]? {
        precondition(command == 6 && index == 0 && size == bytes.count)
        let value: Double
        switch key {
        case "F0md", "F1md", "F0Md", "F1Md":
            precondition(size == 1 && bytes[0] <= 1 && values[key] != nil)
            value = Double(bytes[0])
        case "F0Tg", "F1Tg":
            let prefix = String(key.prefix(2))
            precondition(size == 4 && (values[prefix + "md"] ?? values[prefix + "Md"]) == 1)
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

    // У каждого поддерживаемого варианта проверяем отсутствие пробной записи,
    // выбор правильного ключа, порядок захвата и сохранение контроля между опросами.
    for count in 1...2 {
        for suffix in ["md", "Md"] {
            let fake = FakeFanRegisters(count: count, suffix: suffix)
            let fans = FanController(testing: fake)
            fake.values["F0Ac"] = 0
            fake.values["F0Tg"] = 0
            precondition(FanController.supports(fake) && fake.writes.isEmpty)
            expectFailure { try fans.apply(fraction: 0.3, expectedCount: 3 - count) }
            precondition(fake.writes.isEmpty)
            try fans.apply(fraction: 0.5, expectedCount: count)
            let modes = (0..<count).map { "F\($0)" + suffix }
            let targets = (0..<count).map { "F\($0)Tg" }
            precondition(fake.writes == modes + targets && fake.values["F0Tg"] == 3350)
            precondition(FanController.supports(fake))
            try fans.apply(fraction: 1, expectedCount: count)
            precondition(fake.writes == modes + targets + targets && fake.values["F0Tg"] == 5349)
            try fans.apply(fraction: nil)
            precondition(!fans.isControlling && modes.allSatisfy { fake.values[$0] == 0 })
            precondition(fake.writes.count == count * 4)
        }
    }

    func unsupported(_ configure: (FakeFanRegisters) -> Void) {
        let fake = FakeFanRegisters()
        configure(fake)
        precondition(!FanController.supports(fake))
        let fans = FanController(testing: fake)
        expectFailure { try fans.apply(fraction: 0.9) }
        precondition(fake.writes.isEmpty && !fans.isControlling)
    }
    for count in [0.0, -1, 3, 1.5, .nan, .infinity] { unsupported { $0.values["FNum"] = count } }
    for key in ["FNum", "F0md", "F1md", "F1Tg", "F1Ac", "F1Mn", "F1Mx"] {
        unsupported { $0.values[key] = nil }
    }
    unsupported { $0.values["F1Md"] = 0 }
    unsupported { $0.values["F1md"] = nil; $0.values["F1Md"] = 0 }
    unsupported { $0.values["F1md"] = 3; $0.values["Ftst"] = 0 }
    unsupported { $0.values["F1Mn"] = 0 }
    unsupported { $0.values["F1Mx"] = 1350 }
    unsupported { $0.values["F1Ac"] = .nan }
    unsupported { $0.values["F1Tg"] = .infinity }
    unsupported { $0.overrides["FNum"] = ("ui8", 2, 128) }
    unsupported { $0.overrides["F1Tg"] = ("fpe2", 2, 212) }
    unsupported { $0.overrides["F1Tg"] = ("flt", 4, 128) }
    unsupported { $0.overrides["F1md"] = ("ui8", 1, 128) }
    unsupported { $0.overrides["F1Ac"] = ("flt", 2, 128) }

    // При изменении числа вентиляторов отпускаем только ранее занятые
    // каналы и не задаём новых целей.
    for count in 1...2 {
        let fake = FakeFanRegisters(suffix: "Md")
        fake.values["FNum"] = Double(count)
        let fans = FanController(testing: fake)
        try fans.apply(fraction: 0.7)
        fake.writes.removeAll()
        fake.values["FNum"] = Double(3 - count)
        expectFailure { try fans.apply(fraction: 1) }
        precondition(!fans.isControlling)
        precondition(fake.writes.sorted() == (0..<count).map { "F\($0)Md" })
    }
    let single = FakeFanRegisters(count: 1, suffix: "Md")
    let singleControl = FanController(testing: single)
    single.ignore = "F0Tg"
    expectFailure { try singleControl.apply(fraction: 1) }
    precondition(!singleControl.isControlling && single.values["F0Md"] == 0)
    precondition(single.writes == ["F0Md", "F0Tg", "F0Md"])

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
