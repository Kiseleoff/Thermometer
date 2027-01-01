import Foundation

private enum PowerTestFailure: Error {
    case command, unexpectedSuccess, mismatch(Int)
}

final class FakePower {
    var battery = 0, charger = 2
    var writes: [[String]] = []
    var skipNextWrite = false
    var failAfterBattery = false
    var invalidOutput = false

    func run(_ args: [String]) throws -> String {
        if args == ["-g", "custom"] {
            if invalidOutput { return "Battery Power:\n powermode 0\n" }
            return "Battery Power:\n standby 1\n powermode   \(battery)\nAC Power:\n powermode\t\(charger)\n"
        }
        writes.append(args)
        if skipNextWrite { skipNextWrite = false; return "" }
        guard !args.isEmpty, args.count % 3 == 0 else { throw PowerTestFailure.command }
        for i in stride(from: 0, to: args.count, by: 3) {
            guard args[i+1] == "powermode", let value = Int(args[i+2]), (0...2).contains(value)
            else { throw PowerTestFailure.command }
            switch args[i] {
            case "-b":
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

