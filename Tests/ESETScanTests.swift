import Foundation
import Darwin

// Обычные тесты не вызывают ESET и не требуют установленного антивируса.
func runESETScanTests() throws {
    func rejected<T>(_ request: () throws -> T) throws {
        do { _ = try request() } catch is Failure { return }
        throw Failure("Ожидался отказ от некорректного запроса к сканеру.")
    }
    let paths = ["/tmp/Тест $(echo 1).txt", "/tmp/--local"]
    for profile in ScanProfile.allCases {
        for priority in ScanPriority.allCases {
            let base = ["--scan", "--profile=\(profile.rawValue)", "--profile-priority=\(priority.rawValue)",
                        "--readonly", "--show-scan-info"]
            let local = try ESETScanTool.arguments(.local, profile: profile, priority: priority)
            let items = try ESETScanTool.arguments(.items(paths.map { URL(fileURLWithPath: $0) }),
                                                   profile: profile, priority: priority)
            precondition(local == base + ["--local"] && items == base + paths)
        }
    }
    try rejected { try ESETScanTool.arguments(.items([]), profile: .smart, priority: .normal) }
    try rejected {
        try ESETScanTool.arguments(.items([URL(string: "https://example.org/a")!]), profile: .deep, priority: .idle)
    }
    let json = Data("""
    [
      {"SessionId":7,"Uid":501,"StartTime":102,"State":1,"ProgressCount":456,"DetectedCount":2,"FilePath":"/tmp/path"},
      {"SessionId":9,"Uid":502,"StartTime":100,"State":0},
      {"SessionId":5,"Uid":501,"StartTime":102,"State":0},
      {"SessionId":6,"Uid":501,"StartTime":101,"State":0},
      {"SessionId":0,"Uid":501,"StartTime":101,"State":0},
      {"SessionId":8,"Uid":501,"StartTime":0,"State":0}
    ]
    """.utf8)
    let scans = try ESETScanTool.parseList(json, uid: 501)
    let other = try ESETScanTool.parseList(json, uid: 502)
    let none = try ESETScanTool.parseList(Data("[]".utf8), uid: 501)
    precondition(scans.map(\.session) == [6, 5, 7] && other.map(\.session) == [9] && none.isEmpty)
    precondition(!scans[0].paused && scans[0].count == nil && scans[0].detected == nil)
    precondition(scans[2].paused && scans[2].count == 456 && scans[2].detected == 2)
    precondition(scans[0].started == Date(timeIntervalSince1970: 101))
    try rejected { try ESETScanTool.parseList(json, uid: 0) }
    try rejected { try ESETScanTool.parseList(Data("[{}]".utf8), uid: 501) }
    try rejected { try ESETScanTool.parseList(Data("[broken".utf8), uid: 501) }
    try rejected { try ESETScanTool.parseList(json + Data(repeating: 32, count: 4_194_304), uid: 501) }

    let uid = getuid()
    func scan(_ state: Int, user: UInt32 = uid, start: Int64 = 123) -> ESETScan {
        ESETScan(session: 27, uid: user, start: start, state: state, count: nil, detected: nil)
    }
    let running = scan(0), paused = scan(1)
    precondition(running.id == paused.id)
    for action in [ScanAction.pause, .resume, .stop] {
        try rejected { try ESETScanTool.command(action, for: running, current: []) }
        try rejected { try ESETScanTool.command(action, for: running, current: [scan(0, start: 124)]) }
        try rejected { try ESETScanTool.command(action, for: running, current: [scan(0, user: uid &+ 1)]) }
        try rejected { try ESETScanTool.command(action, for: running, current: [scan(2)]) }
    }
    for user in [UInt32(0), uid &+ 1] {
        let foreign = scan(0, user: user)
        try rejected { try ESETScanTool.command(.stop, for: foreign, current: [foreign]) }
    }
    guard uid != 0 else { return }
    // Перед изменением сверяется новое состояние независимо от более старого снимка интерфейса.
    try rejected { try ESETScanTool.command(.pause, for: running, current: [paused]) }
    try rejected { try ESETScanTool.command(.resume, for: paused, current: [running]) }
    let pause = try ESETScanTool.command(.pause, for: running, current: [running])
    let resume = try ESETScanTool.command(.resume, for: paused, current: [paused])
    let stop = try ESETScanTool.command(.stop, for: paused, current: [paused])
    precondition(pause == "--pause=27" && resume == "--resume=27" && stop == "--stop=27")
}

// Выполняется только при явном запуске интеграционной проверки. Не меняет
// настройки ESET и не управляет ранее запущенными проверками пользователя.
func testESETFixture() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent("thermo-eset-" + UUID().uuidString)
    guard getuid() != 0, try ESETScanTool.list().isEmpty else {
        throw Failure("Для теста нужен обычный пользователь без активных проверок.")
    }
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let payload = String(repeating: "abc def ", count: 256)
    for i in 0..<6500 {
        try Data("\(i) \(payload)".utf8).write(to: folder.appendingPathComponent("sample-\(i).txt"))
    }

    // Не записываем пути проверяемых файлов в модель приложения и журнал.
    // Только здесь читаем текущее имя файла для подтверждения владельца задания.
    func fixtureSession() throws -> ESETScan? {
        let client = Process(), pipe = Pipe()
        client.executableURL = ESETScanTool.executable
        client.arguments = ["--list"]
        client.standardOutput = pipe
        client.standardError = FileHandle.nullDevice
        try client.run()
        let raw = try pipe.fileHandleForReading.readToEnd() ?? Data()
        client.waitUntilExit()
        guard client.terminationStatus == 0,
              let rows = try JSONSerialization.jsonObject(with: raw) as? [[String: Any]] else {
            throw Failure("Нет данных о сеансах ESET.")
        }
        let root = folder.resolvingSymlinksInPath().path
        for row in rows {
            guard let path = row["FilePath"] as? String, path.contains(folder.lastPathComponent) else { continue }
            let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard file == root || file.hasPrefix(root + "/") else { continue }
            let data = try JSONSerialization.data(withJSONObject: [row])
            if let session = try ESETScanTool.parseList(data).first { return session }
        }
        return nil
    }
    func wait(_ seconds: TimeInterval, _ check: () throws -> Bool) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if try check() { return true }
            usleep(75_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }
    let job = try ESETScanTool.launch(.items([folder]), profile: .deep, priority: .lowest) { _ in }
    var ours: ESETScan?
    guard try wait(5, { ours = try fixtureSession(); return ours?.state == 0 }), let session = ours else {
        throw Failure("Не удалось однозначно определить сеанс проверки тестовой папки.")
    }
    func fresh() throws -> ESETScan? { try ESETScanTool.list().first { $0.id == session.id } }
    var resumeIfNeeded = true
    defer {
        if resumeIfNeeded, let row = try? fresh(), row.paused { try? ESETScanTool.apply(.resume, to: row) }
    }
    try ESETScanTool.apply(.pause, to: session)
    guard try wait(4, { try fresh()?.paused == true }), let paused = try fresh(), paused.paused else {
        throw Failure("Проверка тестовой папки не перешла на паузу.")
    }
    try ESETScanTool.apply(.resume, to: paused)
    guard try wait(4, { try fresh()?.paused != true }) else {
        throw Failure("Проверка тестовой папки не возобновилась.")
    }
    resumeIfNeeded = false
    guard try wait(25, { try !job.isRunning && fresh() == nil }), job.terminationStatus == 0 else {
        throw Failure("Проверка тестовой папки не завершилась успешно.")
    }
    try fm.removeItem(at: folder)
    precondition(!fm.fileExists(atPath: folder.path))
    print("ESET проверил тестовую папку. Пауза и продолжение подтверждены, временные файлы удалены.")
}
