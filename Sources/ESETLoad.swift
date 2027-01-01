import Foundation
import Darwin

struct ESETProcessReading: Equatable {
    let pid: Int32
    let name: String
    let percent: Double
    let started: UInt64

    init(pid: Int32, name: String, percent: Double, started: UInt64 = 0) {
        self.pid = pid
        self.name = name
        self.percent = percent
        self.started = started
    }

    var displayName: String {
        switch name {
        case "scand": "Сканер файлов"
        case "odscan", "odfeeder": "Проверка по требованию"
        case "oaeventd": "Мониторинг доступа к файлам"
        case "com.eset.endpoint", "ESET Real-time File System Protection": "Защита файлов"
        case "com.eset.network", "ESET Web and Email Protection": "Веб-защита и почта"
        case "com.eset.firewall", "firewalld", "ESET Network Access Protection": "Сетевой экран"
        case "netprotd": "Проверка сетевых протоколов"
        case "updated", "upd": "Обновление антивируса"
        case "schedd": "Планировщик проверок"
        case "ESET Cyber Security Agent": "Агент ESET"
        case "EsetFinderExtension": "Расширение Finder"
        default: name
        }
    }
}

// Отдельно от рейтинга в главном окне. Учитываем все процессы антивируса,
// даже если в текущем замере ни один из них не попал в верхние строки.
final class ESETLoadSampler {
    private static let package = "/Applications/ESET Cyber Security.app/Contents/"
    private static let extensions = "/Library/SystemExtensions/"
    private var table = [kinfo_proc]()
    private var pathBuffer = [CChar](repeating: 0, count: 4096)

    static func executableName(_ path: String) -> String? {
        guard !path.hasSuffix("/"), !path.contains("/../"),
              let file = path.split(separator: "/").last else { return nil }
        if path.hasPrefix(package) { return String(file) }
        guard path.hasPrefix(extensions) else { return nil }
        let parts = path.dropFirst(extensions.count).split(separator: "/")
        guard parts.count == 5, UUID(uuidString: String(parts[0])) != nil,
              parts[2] == "Contents", parts[3] == "MacOS",
              ["com.eset.network", "com.eset.firewall", "com.eset.endpoint"].contains(String(file)),
              parts[1] == "\(file).systemextension" else { return nil }
        return String(file)
    }

    // Время запуска хранится с точностью до микросекунды и доступно также
    // для системных служб. При росте числа процессов повторяем чтение.
    private func processCount() -> Int? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<3 {
            if table.isEmpty {
                var size = 0
                guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
                table = Array(repeating: kinfo_proc(), count: size / stride + 64)
            }
            var bytes = table.count * stride
            let status = table.withUnsafeMutableBytes {
                sysctl(&mib, 3, $0.baseAddress, &bytes, nil, 0)
            }
            if status == 0 { return bytes / stride }
            guard errno == ENOMEM else { return nil }
            table.removeAll()
        }
        return nil
    }

    private func executable(_ pid: Int32) -> String? {
        guard proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 else { return nil }
        // Не создаём строки с путями посторонних программ.
        guard strncmp(pathBuffer, Self.package, Self.package.utf8.count) == 0 ||
              strncmp(pathBuffer, Self.extensions, Self.extensions.utf8.count) == 0 else { return nil }
        return Self.executableName(String(cString: pathBuffer))
    }

    // macOS не заполняет p_pctcpu, а proc_pid_rusage для чужих служб
    // недоступен. Считываем из ps только PID и процент одного ядра.
    private func usage(_ pids: [Int32]) -> [Int32: Double]? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", pids.map(String.init).joined(separator: ","), "-o", "pid=", "-o", "pcpu="]
        task.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        // Обработчик завершения избавляет фоновую очередь от лишнего
        // ожидания цикла RunLoop при каждом вызове waitUntilExit().
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        do {
            try task.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            guard done.wait(timeout: .now()+1) == .success,
                  task.terminationStatus == 0 else { return nil }
            var values: [Int32: Double] = [:]
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.count == 2, let pid = Int32(fields[0]),
                      let value = Double(fields[1]), value.isFinite, value >= 0 else { continue }
                values[pid] = value
            }
            return values
        } catch { return nil }
    }

    // Вызывать с одной последовательной фоновой очереди.
    func sample() -> [ESETProcessReading]? {
        guard let count = processCount() else { return nil }
        var entries: [(pid: Int32, name: String, started: UInt64)] = []
        for i in 0..<count {
            let proc = table[i].kp_proc
            let start = proc.p_un.__p_starttime
            guard proc.p_pid > 1, start.tv_sec > 0, start.tv_usec >= 0,
                  let name = executable(proc.p_pid) else { continue }
            let started = UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)
            entries.append((proc.p_pid, name, started))
        }
        if entries.isEmpty { return [] }
        guard let values = usage(entries.map(\.pid)) else { return nil }
        return entries.compactMap { row -> ESETProcessReading? in
            guard let value = values[row.pid] else { return nil }
            return ESETProcessReading(pid: row.pid, name: row.name, percent: value, started: row.started)
        }.sorted { $0.percent == $1.percent ? $0.pid < $1.pid : $0.percent > $1.percent }
    }
}

struct ESETLoadTracker {
    private struct Episode {
        let started: UInt64
        let name: String
        let since: TimeInterval
        var sent = false
    }

    private var active: [Int32: Episode] = [:]
    private var lastTime: TimeInterval?

    mutating func reset() {
        active.removeAll()
        lastTime = nil
    }

    // Строго выше 50 % дольше 60 секунд подряд. Потеря замера, смена
    // процесса или длительный разрыв начинают отсчёт заново.
    mutating func update(_ rows: [ESETProcessReading]?, at seconds: TimeInterval) -> [ESETProcessReading] {
        guard let rows, seconds.isFinite else { reset(); return [] }
        if let lastTime, seconds < lastTime || seconds - lastTime > 5 { reset() }
        lastTime = seconds
        var pending: [Int32: Episode] = [:]
        var alerts: [ESETProcessReading] = []
        for row in rows where row.percent.isFinite && row.percent > 50 && pending[row.pid] == nil {
            var episode = Episode(started: row.started, name: row.name, since: seconds)
            if let prior = active[row.pid], prior.started == row.started, prior.name == row.name {
                episode = prior
            }
            if !episode.sent && seconds - episode.since > 60 {
                episode.sent = true
                alerts.append(row)
            }
            pending[row.pid] = episode
        }
        active = pending
        return alerts
    }
}
