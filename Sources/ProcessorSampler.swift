import Foundation
import Darwin

struct ComponentLoad: Equatable {
    let key: ProcessKey
    let name: String
    let percent: Double
}

struct ProcessorLoad: Equatable {
    let pid: Int32
    let name: String
    var percent: Double
    var parent: Int32 = 0
    var target: ApplicationTarget?
    var components: [ComponentLoad] = []
    var members: [ProcessKey] { components.dropFirst().map(\.key) }
}

struct ProcessorSnapshot: Equatable {
    let totalPercent: Double?
    let processes: [ProcessorLoad]
}

// Один экземпляр на последовательную фоновую очередь. Доли отдельных
// процессов соответствуют одному ядру, общая загрузка учитывает все ядра.
final class ProcessorSampler {
    typealias Ticks = (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)
    private var previous: Ticks?
    private var sampledAt = Date.distantPast

    func sample(apps: [ApplicationTarget]) -> ProcessorSnapshot? {
        let total = sampleTotal()
        guard let processes = Self.processes(), !processes.isEmpty else { return nil }
        let rows = Self.group(processes, apps: apps)
        return ProcessorSnapshot(totalPercent: total, processes: rows)
    }

    func sampleTotal() -> Double? {
        let now = Date()
        let ticks = Self.cpuTicks()
        let elapsed = now.timeIntervalSince(sampledAt)
        var total: Double?
        if let previous, let ticks, elapsed > 0, elapsed < 12 {
            total = Self.usage(from: previous, to: ticks)
        }
        sampledAt = now
        previous = ticks
        return total
    }

    private static func cpuTicks() -> Ticks? {
        let port = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        var data = host_cpu_load_info()
        let capacity = MemoryLayout.size(ofValue: data) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &data) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(port, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard status == KERN_SUCCESS, count == capacity else { return nil }
        return data.cpu_ticks
    }

    static func usage(from a: Ticks, to b: Ticks) -> Double? {
        // Счётчики 32-битные и со временем переполняются.
        let busy = Double(b.user &- a.user) + Double(b.system &- a.system) + Double(b.nice &- a.nice)
        let total = busy + Double(b.idle &- a.idle)
        return total > 0 ? 100 * busy / total : nil
    }

    private static func processes() -> [ProcessorLoad]? {
        // proc_pidinfo недоступен для чужих служб. Системная ps с ключом -c
        // показывает имена без аргументов и путей. -r сортирует по убыванию ЦП.
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-A", "-c", "-r", "-ww", "-o", "pid=", "-o", "ppid=", "-o", "pcpu=", "-o", "comm="]
        task.environment = ["LANG": "en_US.UTF-8", "LC_NUMERIC": "C", "PATH": "/usr/bin:/bin"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { return nil }
            return parse(String(decoding: data, as: UTF8.self), excluding: task.processIdentifier)
        } catch { return nil }
    }

    static func parse(_ output: String, excluding pidToSkip: Int32) -> [ProcessorLoad] {
        var rows: [ProcessorLoad] = []
        output.enumerateLines { line, _ in
            let fields = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard fields.count == 4, let pid = Int32(fields[0]), pid >= 0, pid != pidToSkip,
                  let parent = Int32(fields[1]), parent >= 0,
                  let percent = Double(fields[2]), percent.isFinite, percent >= 0 else { return }
            let name = fields[3].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            rows.append(ProcessorLoad(pid: pid, name: name, percent: percent, parent: parent))
        }
        return rows
    }

    // В списке остаются все обычные приложения, включая те, которые уже
    // снизили нагрузку, и самые активные системные и фоновые процессы.
    static func group(_ rows: [ProcessorLoad], apps: [ApplicationTarget]) -> [ProcessorLoad] {
        let processes = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var visible: [Int32: ProcessorLoad] = [:]
        for app in apps where app.key.current != nil {
            guard var item = processes[app.key.pid] else { continue }
            item.target = app
            item.components = [ComponentLoad(key: app.key, name: item.name, percent: item.percent)]
            visible[item.pid] = item
        }
        var services: [ProcessorLoad] = []
        for row in rows where visible[row.pid] == nil {
            var parent = row.parent
            for _ in 0..<12 {
                if parent <= 1 || visible[parent] != nil { break }
                guard let next = processes[parent]?.parent, next != parent else { break }
                parent = next
            }
            if let app = visible[parent]?.target, let member = ProcessKey.read(row.pid), app.owns(member) {
                visible[parent]?.components.append(ComponentLoad(key: member, name: row.name, percent: row.percent))
                visible[parent]?.percent += row.percent
            } else if services.count < 6 && row.percent > 0 {
                services.append(row)
            }
        }
        return (Array(visible.values) + services).sorted {
            $0.percent == $1.percent ? $0.pid < $1.pid : $0.percent > $1.percent
        }
    }
}
