import Foundation
import Darwin

// Запускаем копии бинарника самих тестов. Цель не выбирается по имени,
// а ограничитель родителя не получает доступа к посторонним процессам.
private func brakeFixture(_ arguments: [String]) throws -> Process {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--test-brake-parent"] + arguments
    try child.run()
    return child
}

func runBrakeParent() throws {
    let args = Array(CommandLine.arguments.dropFirst(2))
    if args == ["work"] {
        alarm(15)
        while true { _ = mach_absolute_time() }
    }

    alarm(4)
    guard args.count == 3, let pid = Int32(args[0]), let seconds = UInt64(args[1]),
          let micros = UInt64(args[2]), let parent = ProcessKey.read(getppid()),
          let path = ProcessKey.executable(getpid()), ProcessKey.executable(parent.pid) == path,
          ProcessKey.executable(pid) == path else { throw Failure("Неверные параметры стенда.") }
    let key = ProcessKey(pid: pid, seconds: seconds, micros: micros)
    guard key.current?.pbi_ppid == UInt32(parent.pid) else {
        throw Failure("Процесс не принадлежит этому запуску тестов.")
    }
    let brake = try CPUBrake(keys: [key], percent: 50)
    // Выходим именно во время остановки нагрузки, без вызова stop() и deinit.
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    while brake.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
        if key.current?.pbi_status == UInt32(SSTOP) {
            withExtendedLifetime(brake) { _exit(42) }
        }
        usleep(2_000)
    }
    brake.stop()
    throw Failure("Не удалось дождаться остановки тестового процесса.")
}

func runBrakeTests() throws {
    let work = try brakeFixture(["work"])
    let pid = work.processIdentifier
    defer {
        // Даже при поломке ограничителя завершаем только своего потомка.
        if work.isRunning, ProcessKey.info(pid)?.pbi_ppid == UInt32(getpid()) {
            _ = kill(pid, SIGKILL)
        }
        work.waitUntilExit()
    }
    usleep(120_000)
    guard let key = ProcessKey.read(pid), key.current?.pbi_ppid == UInt32(getpid()) else {
        throw Failure("Не удалось запустить тестовую нагрузку.")
    }

    // Оба счётчика используют одну единицу времени mach_absolute_time.
    func ticks() throws -> UInt64 {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard key.current != nil, proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else {
            throw Failure("Тестовая нагрузка завершилась раньше времени.")
        }
        return info.pti_total_user + info.pti_total_system
    }
    func usage(_ seconds: TimeInterval) throws -> Double {
        let start = mach_absolute_time(), cpu = try ticks()
        Thread.sleep(forTimeInterval: seconds)
        return Double(try ticks() - cpu) / Double(mach_absolute_time() - start)
    }
    let before = try usage(0.6)
    guard before > 0.75 else { throw Failure("Недостаточно свободного времени ЦП для проверки.") }

    let brake = try CPUBrake(keys: [key], percent: 50)
    defer { brake.stop() }
    let during = try usage(2)
    guard brake.isRunning, during > 0.30, during < 0.68, during < before * 0.75 else {
        throw Failure("Ожидалось ограничение 50 %, замерено \(Int(during * 100)) %.")
    }
    brake.stop()
    Thread.sleep(forTimeInterval: 0.4)
    let after = try usage(0.7)
    guard !brake.isRunning, after > before * 0.8 else {
        throw Failure("Скорость после снятия ограничения не восстановилась.")
    }

    // Моделируем повторную выдачу номера другому процессу.
    let stale = ProcessKey(pid: pid, seconds: key.seconds - 1, micros: key.micros)
    let ignored = try? CPUBrake(keys: [stale], percent: 50)
    let unchanged = try usage(0.55)
    ignored?.stop()
    guard unchanged > before * 0.8 else { throw Failure("Не учтено время запуска процесса.") }

    let controller = try brakeFixture([String(pid), String(key.seconds), String(key.micros)])
    controller.waitUntilExit()
    guard controller.terminationReason == .exit, controller.terminationStatus == 42 else {
        throw Failure("Не удалось воспроизвести аварийный выход управляющей программы.")
    }
    Thread.sleep(forTimeInterval: 0.4)
    let recovered = try usage(0.7)
    guard recovered > before * 0.8 else {
        throw Failure("После выхода управляющей программы нагрузка не возобновилась.")
    }
    let values = [before, during, after, unchanged, recovered].map { String(Int(($0 * 100).rounded())) }
    print("ЦП до, при ограничении, после, при устаревшем номере и после сбоя, % - " + values.joined(separator: ", "))
}
