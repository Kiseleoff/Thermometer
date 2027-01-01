import Foundation
import Security
import Darwin

enum ScanPriority: String, CaseIterable {
    case normal, lower, lowest, idle
    var title: String {
        switch self {
        case .normal: "Обычный"
        case .lower: "Ниже обычного"
        case .lowest: "Низкий"
        case .idle: "В простое"
        }
    }
}

enum ScanProfile: String, CaseIterable {
    case smart = "@Smart scan", deep = "@In-depth scan"
    var title: String { self == .smart ? "Умная" : "Углублённая" }
}

enum ScanScope {
    case items([URL]), local
}

struct ESETScan: Decodable, Equatable, Identifiable {
    let session: Int
    let uid: UInt32
    let start: Int64
    let state: Int
    let count: Int?
    let detected: Int?

    // Идентификатор без времени старта может относиться к другой проверке.
    var id: String { "\(uid)/\(session)/\(start)" }
    var paused: Bool { state == 1 }
    var started: Date { Date(timeIntervalSince1970: TimeInterval(start)) }
    enum CodingKeys: String, CodingKey {
        case session = "SessionId", uid = "Uid", start = "StartTime", state = "State"
        case count = "ProgressCount", detected = "DetectedCount"
    }
}

enum ScanAction: String {
    case pause, resume, stop
    var title: String {
        switch self {
        case .pause: "Пауза"
        case .resume: "Продолжить"
        case .stop: "Остановить"
        }
    }
}

// Только штатные операции проверки по требованию. Нет команд изменения
// параметров защиты, повышения прав и доступа к сеансам другого пользователя.
enum ESETScanTool {
    static let executable = URL(fileURLWithPath: "/Applications/ESET Cyber Security.app/Contents/MacOS/odscan")
    static func verify() throws {
        let flags = SecCSFlags(rawValue: 0)
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = "anchor apple generic and identifier \"com.eset.odscan\" and certificate leaf[subject.OU] = \"P8DQRXPVLP\""
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              SecStaticCodeCreateWithPath(executable as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw Failure("Не удалось проверить утилиту сканирования ESET. Проверьте установку антивируса.")
        }
    }

    static func arguments(_ scope: ScanScope, profile: ScanProfile, priority: ScanPriority) throws -> [String] {
        let base = ["--scan", "--profile=" + profile.rawValue, "--profile-priority=" + priority.rawValue,
                    "--readonly", "--show-scan-info"]
        switch scope {
        case .local: return base + ["--local"]
        case .items(let urls):
            guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") }) else {
                throw Failure("Выберите файл или папку для проверки.")
            }
            return base + urls.map(\.path)
        }
    }

    static func parseList(_ data: Data, uid: uid_t = getuid()) throws -> [ESETScan] {
        guard uid != 0, data.count <= 4_194_304, let rows = try? JSONDecoder().decode([ESETScan].self, from: data)
        else { throw Failure("ESET не вернул список проверок в ожидаемом формате.") }
        return rows.filter { $0.uid == uid && $0.session > 0 && $0.start > 0 }
            .sorted { ($0.start, $0.session) < ($1.start, $1.session) }
    }

    static func command(_ action: ScanAction, for scan: ESETScan, current: [ESETScan]) throws -> String {
        guard scan.uid == getuid(), scan.uid != 0, scan.session > 0,
              let fresh = current.first(where: { $0.id == scan.id }),
              fresh.state == 0 || fresh.state == 1,
              action == .stop || (action == .pause && !fresh.paused) || (action == .resume && fresh.paused)
        else { throw Failure("Проверка уже завершилась или сменила состояние. Обновите список.") }
        return "--\(action.rawValue)=\(fresh.session)"
    }

    private static func process(_ arguments: [String]) throws -> Process {
        try verify()
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return p
    }

    // Долгая проверка обслуживается ESET. Её клиент может жить до конца
    // сканирования, поэтому команды списка и паузы идут независимо от него.
    static func launch(_ scope: ScanScope, profile: ScanProfile, priority: ScanPriority,
                       finished: @escaping (Int32) -> Void) throws -> Process {
        let p = try process(arguments(scope, profile: profile, priority: priority))
        p.standardOutput = FileHandle.nullDevice
        p.terminationHandler = { finished($0.terminationStatus) }
        try p.run()
        return p
    }

    private static func request(_ arguments: [String]) throws -> Data {
        let p = try process(arguments)
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        // Короткий запрос запускает отдельный клиент, не саму проверку.
        let deadline = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now()+6, execute: deadline)
        defer { deadline.cancel() }
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw Failure("ESET не подтвердил запрос. Проверьте состояние антивируса и повторите.")
        }
        return data
    }

    static func list() throws -> [ESETScan] { try parseList(request(["--list"])) }

    static func apply(_ action: ScanAction, to scan: ESETScan) throws {
        let argument = try command(action, for: scan, current: list())
        _ = try request([argument])
    }
}
