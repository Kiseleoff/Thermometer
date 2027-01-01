import Darwin

// CPU-время и mach_absolute_time измеряются в одинаковых тиках.
// У каждого процесса свой бюджет. Пока бюджет не исчерпан, никаких
// сигналов нет. Несколько занятых потоков расходуют его быстрее.
private struct Budget {
    let key: ProcessKey
    var lastCPU: UInt64?
    var lastWall: UInt64 = 0
    var debt: Double = 0
    var paused = false
    var idle = false

    private func mark(_ value: Int32) -> Bool {
        var number = value
        return Darwin.write(STDOUT_FILENO, &number, 4) == 4
    }

    mutating func resume() {
        guard paused else { return }
        if let b = key.current, b.pbi_flags & UInt32(PROC_FLAG_TRACED) == 0 {
            if Darwin.kill(key.pid, SIGCONT) != 0 && errno != ESRCH { return }
        }
        paused = false
        _ = mark(-key.pid)
    }

    mutating func step(_ fraction: Double, ticksPerSecond: Double) -> Bool {
        guard let b = key.current, b.pbi_flags & UInt32(PROC_FLAG_TRACED) == 0 else { return false }
        if b.pbi_status == SSTOP && !paused {
            lastCPU = nil
            debt = 0
            return true
        }
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(key.pid, PROC_PIDTASKINFO, 0, &task, size) == size else { return false }
        let cpu = task.pti_total_user &+ task.pti_total_system
        let now = mach_absolute_time()
        defer { lastCPU = cpu; lastWall = now }
        guard let lastCPU, cpu >= lastCPU, now > lastWall else { resume(); return true }
        let cost = Double(cpu - lastCPU)
        idle = cost < ticksPerSecond * 0.001 && !paused
        let allowed = Double(now - lastWall) * fraction
        // Не накапливаем долг на многие секунды при резком всплеске.
        debt = min(ticksPerSecond * 0.22 * fraction, max(-ticksPerSecond * 0.015 * fraction, debt + cost - allowed))
        if debt <= ticksPerSecond * 0.001 {
            resume()
        } else if !paused {
            guard key.current != nil, mark(key.pid) else { return false }
            if Darwin.kill(key.pid, SIGSTOP) == 0 {
                paused = true
            } else {
                _ = mark(-key.pid)
                return false
            }
        }
        return true
    }
}

@main
struct BrakeWorker {
    static func main() {
        let args = CommandLine.arguments
        let parent = getppid()
        guard getuid() != 0, geteuid() == getuid(), parent > 1, args.count > 2,
              let percent = Int(args[1]), [25, 50, 100].contains(percent) else { return }
        var keys = Set<ProcessKey>()
        for arg in args.dropFirst(2) {
            let parts = arg.split(separator: ".")
            guard parts.count == 3, let pid = Int32(parts[0]), pid > 1, pid != parent,
                  let sec = UInt64(parts[1]), let usec = UInt64(parts[2]) else { continue }
            let key = ProcessKey(pid: pid, seconds: sec, micros: usec)
            if key.current != nil { keys.insert(key) }
        }
        signal(SIGPIPE, SIG_IGN)
        // Даже при задержке чтения событий не блокируемся с задачей на паузе.
        guard fcntl(STDOUT_FILENO, F_SETFL, O_NONBLOCK) == 0 else { return }
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let ticksPerSecond = 1e9 * Double(info.denom) / Double(info.numer)
        let fraction = Double(percent) / 100
        var sources = keys.map { Budget(key: $0) }
        defer { for i in sources.indices { sources[i].resume() } }
        var channel = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
        while !sources.isEmpty && getppid() == parent {
            for i in sources.indices.reversed() {
                if !sources[i].step(fraction, ticksPerSecond: ticksPerSecond) {
                    sources[i].resume()
                    sources.remove(at: i)
                }
            }
            // Пишущий конец родителя закрыт или возникла ошибка канала.
            let idle = sources.allSatisfy { $0.idle && !$0.paused }
            if Darwin.poll(&channel, 1, idle ? 150 : 15) != 0 { break }
        }
    }
}
