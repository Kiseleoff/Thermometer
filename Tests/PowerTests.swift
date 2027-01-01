import Foundation

private enum PowerTestFailure: Error {
    case command, unexpectedSuccess, mismatch(Int)
}

final class FakePower {
    var battery = 0, charger = 2
    var hasBattery = true
    var setting = "powermode"
    var supportsLowPower = true
    var capabilities: String?
    var custom: String?
    var writes: [[String]] = []
    var skipNextWrite = false
    var failAfterBattery = false
    var invalidOutput = false

    func run(_ args: [String]) throws -> String {
        if args == ["-g", "cap"] {
            if let capabilities { return capabilities }
            return "Capabilities for AC Power:\n sleep\n" + (supportsLowPower ? " lowpowermode\n" : "")
                + (setting == "powermode" ? " highpowermode\n" : "")
        }
        if args == ["-g", "custom"] {
            if let custom { return custom }
            if invalidOutput { return "Battery Power:\n powermode 0\n" }
            let portable = "Battery Power:\n standby 1\n \(setting)   \(battery)\n"
            return (hasBattery ? portable : "") + "AC Power:\n \(setting)\t\(charger)\n"
        }
        writes.append(args)
        if skipNextWrite { skipNextWrite = false; return "" }
        guard !args.isEmpty, args.count % 3 == 0 else { throw PowerTestFailure.command }
        for i in stride(from: 0, to: args.count, by: 3) {
            guard supportsLowPower, args[i+1] == setting, let value = Int(args[i+2]),
                  (0...2).contains(value), value != 2 || setting == "powermode"
            else { throw PowerTestFailure.command }
            switch args[i] {
            case "-b" where hasBattery:
                battery = value
                if failAfterBattery { failAfterBattery = false; throw PowerTestFailure.command }
            case "-c": charger = value
            default: throw PowerTestFailure.command
            }
        }
        return ""
    }
}

func runPowerTests() throws {
    let fs = FileManager.default
    let folder = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fs.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fs.removeItem(at: folder) }
    let file = folder.appendingPathComponent("journal.plist")
    var saved: Bool { fs.fileExists(atPath: file.path) }
    func expect(_ condition: Bool, line: Int = #line) throws {
        if !condition { throw PowerTestFailure.mismatch(line) }
    }
    func expectFailure(_ action: () throws -> Void) throws {
        do { try action() } catch let error as LocalizedError {
            try expect(error.errorDescription?.isEmpty == false)
            return
        }
        throw PowerTestFailure.unexpectedSuccess
    }
    let fake = FakePower()
    func newManager() -> PowerManager { PowerManager(journal: file, pmset: fake.run) }
    var manager = newManager()
    try manager.recover()
    try manager.setLimited(false)
    try expect(!saved && fake.writes.isEmpty)
    try manager.setLimited(true)
    try manager.setLimited(true)
    try expect(saved && manager.isLimited && fake.writes.count == 1 && fake.battery == 1 && fake.charger == 1)
    let attrs = try fs.attributesOfItem(atPath: file.path)
    try expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    try manager.setLimited(false)
    try expect(!saved && !manager.isLimited && fake.battery == 0 && fake.charger == 2)

    // Уже включённое энергосбережение не требует создания журнала или записи.
    fake.writes = []
    fake.battery = 1; fake.charger = 1
    try manager.setLimited(true)
    try expect(manager.isLimited && !saved)
    try manager.setLimited(false)
    try expect(fake.writes.isEmpty)

    // После перезапуска возвращается только реально изменённый источник.
    fake.charger = 2
    try manager.setLimited(true)
    try expect(fake.writes == [["-c", "powermode", "1"]])
    fake.battery = 2
    manager = newManager()
    try manager.recover()
    try expect(!saved && fake.battery == 2 && fake.charger == 2 && fake.writes.last == ["-c", "powermode", "2"])

    // При ручном переключении не перезаписываем выбор и снимаем второе ограничение.
    try manager.setLimited(true)
    fake.battery = 0
    try expectFailure { try manager.setLimited(true) }
    try expectFailure { try manager.setLimited(true) }
    try expect(!manager.isLimited && !saved && fake.battery == 0 && fake.charger == 2)
    try manager.setLimited(false)
    try manager.setLimited(true)
    fake.charger = 0
    try manager.setLimited(false)
    try expect(fake.battery == 0 && fake.charger == 0 && !saved)

    // При ошибках сверяем фактические режимы и откатываем частичное применение.
    fake.failAfterBattery = true
    try expectFailure { try manager.setLimited(true) }
    try expect(!saved && !manager.isLimited && fake.battery == 0 && fake.charger == 0)
    fake.skipNextWrite = true
    try expectFailure { try manager.setLimited(true) }
    try expect(!saved && !manager.isLimited)
    try manager.setLimited(true)
    fake.skipNextWrite = true
    try expectFailure { try manager.setLimited(false) }
    try expect(saved)
    try manager.setLimited(false)
    try expect(!saved && fake.battery == 0 && fake.charger == 0)

    // У настольного Mac есть только сеть. Обе схемы сохраняют свой ключ при перезапуске.
    fake.hasBattery = false
    for (setting, start) in [("powermode", 2), ("lowpowermode", 0)] {
        fake.setting = setting
        fake.charger = start
        fake.writes = []
        let reported = try manager.readModes()
        try expect(reported == ["-c": start] && fake.writes.isEmpty)
        try manager.setLimited(true)
        try expect(saved && fake.charger == 1 && fake.writes == [["-c", setting, "1"]])
        manager = newManager()
        try manager.recover()
        try expect(!saved && fake.charger == start && fake.writes.last == ["-c", setting, String(start)])
    }

    // У ноутбука с lowpowermode изменяем только те профили, которые ещё не экономят энергию.
    fake.hasBattery = true
    fake.writes = []
    fake.battery = 1
    fake.capabilities = "Capabilities for Battery Power:\n lowpowermode\n"
    try manager.setLimited(true)
    try expect(fake.writes == [["-c", "lowpowermode", "1"]])
    fake.capabilities = nil
    // При изменении схемы или исчезновении батареи сохраняем журнал до надёжного восстановления.
    fake.setting = "powermode"
    try expectFailure { try manager.setLimited(false) }
    fake.setting = "lowpowermode"
    fake.hasBattery = false
    try expectFailure { try manager.recover() }
    try expect(saved && fake.writes.count == 1)
    fake.hasBattery = true
    try manager.recover()
    try expect(!saved && fake.writes.last == ["-c", "lowpowermode", "0"] && fake.battery == 1)

    // Старый журнал допустим только при наличии обоих профилей с powermode.
    try PropertyListEncoder().encode(["-b": 0, "-c": 2]).write(to: file)
    fake.writes = []
    fake.charger = 1
    try expectFailure { try manager.recover() }
    try expect(saved && fake.writes.isEmpty)
    fake.setting = "powermode"
    try manager.recover()
    try expect(!saved && fake.writes == [["-b", "powermode", "0", "-c", "powermode", "2"]])

    // Отклоняем отсутствующие возможности, неполные данные и смешанные форматы.
    fake.writes = []
    fake.supportsLowPower = false
    try expectFailure { try manager.setLimited(true) }
    fake.supportsLowPower = true
    for incomplete in [
        "Capabilities for UPS Power:\n lowpowermode\n highpowermode\n",
        "Capabilities for AC Power:\n lowpowermode\n",
        "Capabilities for Battery Power:\n lowpowermode\nCapabilities for AC Power:\n highpowermode\n"
    ] {
        fake.capabilities = incomplete
        try expectFailure { try manager.setLimited(true) }
        try expect(!saved && fake.writes.isEmpty)
    }
    fake.capabilities = nil
    for malformed in [
        "", "AC Power:\n sleep 1", "AC Power:\n lowpowermode 2",
        "Battery Power:\n sleep 1\nAC Power:\n powermode 0",
        "Battery Power:\n lowpowermode 0\nAC Power:\n powermode 0",
        "AC Power:\n powermode 0\n lowpowermode 1",
        "AC Power:\n powermode 0\n powermode 0",
        "AC Power:\n powermode 0\nAC Power:\n",
        "AC Power:\n lowpowermode 1 extra",
        "powermode 0\nAC Power:\n powermode 0"
    ] {
        fake.custom = malformed
        try expectFailure { try manager.setLimited(true) }
        try expect(!saved && fake.writes.isEmpty)
    }
    fake.custom = nil
    // Неполные показания и ошибочный журнал не должны приводить к записи в систему.
    fake.invalidOutput = true
    fake.writes = []
    try expectFailure { try manager.setLimited(true) }
    try expect(!saved && fake.writes.isEmpty)
    fake.invalidOutput = false
    try PropertyListEncoder().encode(["-a": 2]).write(to: file)
    try expectFailure { try manager.recover() }
    try expect(saved && fake.writes.isEmpty)
}

