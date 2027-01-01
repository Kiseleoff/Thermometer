import Foundation
import Darwin

// Отдельный непривилегированный процесс. Читающий конец канала есть
// только у него, пишущий - у интерфейса. При закрытии канала он снимает
// свои короткие паузы, даже если интерфейс был принудительно завершён.
final class CPUBrake {
    private let process = Process()
    private let lifetime = Pipe()
    private let watcher = DispatchGroup()
    private(set) var keys: Set<ProcessKey>
    let percent: Int
    var isRunning: Bool { process.isRunning }

    init(keys: [ProcessKey], percent: Int) throws {
        let eligible = keys.filter { key in
            guard let b = key.current, b.pbi_status != SSTOP, b.pbi_flags & UInt32(PROC_FLAG_TRACED) == 0 else { return false }
            return Darwin.kill(key.pid, 0) == 0
        }
        guard !eligible.isEmpty, [25, 50, 100].contains(percent),
              let executable = Bundle.main.executableURL else {
            throw Failure("Нет доступных процессов для замедления.")
        }
        self.percent = percent
        self.keys = Set(eligible)
        let folder = executable.deletingLastPathComponent()
        let helpers = folder.lastPathComponent == "MacOS" ?
            folder.deletingLastPathComponent().appendingPathComponent("Helpers") : folder
        process.executableURL = helpers.appendingPathComponent("ThermoBrake")
        process.arguments = ["\(percent)"] + eligible.map { "\($0.pid).\($0.seconds).\($0.micros)" }
        let events = Pipe()
        process.standardInput = lifetime
        process.standardOutput = events
        process.standardError = FileHandle.nullDevice
        try process.run()
        let read = events.fileHandleForReading
        // Если аварийно закроется сам ограничитель, основной процесс
        // восстановит только те задачи, для которых получил отметку паузы.
        let index = Dictionary(eligible.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        DispatchQueue.global(qos: .utility).async(group: watcher) {
            var pending = Set<ProcessKey>()
            var buffer = Data()
            while true {
                let bytes = read.availableData
                if bytes.isEmpty { break }
                buffer.append(bytes)
                while buffer.count >= 4 {
                    let event = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
                    buffer.removeFirst(4)
                    if event != .min, let key = index[abs(event)] {
                        if event > 0 { pending.insert(key) } else { pending.remove(key) }
                    }
                }
            }
            for key in pending {
                if let b = key.current, b.pbi_status == SSTOP, b.pbi_flags & UInt32(PROC_FLAG_TRACED) == 0 {
                    Darwin.kill(key.pid, SIGCONT)
                }
            }
        }
    }

    func stop() {
        try? lifetime.fileHandleForWriting.close()
        _ = watcher.wait(timeout: .now()+0.25)
    }

    deinit { try? lifetime.fileHandleForWriting.close() }
}
