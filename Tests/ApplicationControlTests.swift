import AppKit
import Darwin

// Тесты управляют исключительно собственными дочерними процессами. Макет
// не открывает окна и завершится сам даже при аварийном выходе тестов.
private struct AppControlTestError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func waitForTestApp(_ condition: () -> Bool) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    repeat {
        if condition() { return true }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
    } while ProcessInfo.processInfo.systemUptime < deadline
    return condition()
}

private func buildTestApp(in directory: URL, identifier: String) throws -> URL {
    let contents = directory.appendingPathComponent("ThermoFixture.app/Contents")
    let executable = contents.appendingPathComponent("MacOS/ThermoFixture")
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL",
                "CFBundleName": "ThermoFixture", "CFBundleExecutable": "ThermoFixture",
                "CFBundleVersion": "1"]
    let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try plist.write(to: contents.appendingPathComponent("Info.plist"))
    let source = directory.appendingPathComponent("main.swift")
    try """
    import AppKit
    final class Delegate: NSObject, NSApplicationDelegate {
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            CommandLine.arguments.contains("--refuse") ? .terminateCancel : .terminateNow
        }
    }
    alarm(15)
    if CommandLine.arguments.contains("--companion") {
        let parent = getppid()
        while getppid() == parent && parent > 1 { usleep(100_000) }
        exit(0)
    }
    let companion = Process()
    companion.executableURL = Bundle.main.executableURL
    companion.arguments = ["--companion"]
    try companion.run()
    let delegate = Delegate()
    let app = NSApplication.shared
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
    """.write(to: source, atomically: true, encoding: .utf8)
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compiler.arguments = ["swiftc", "-swift-version", "5", source.path, "-o", executable.path]
    try compiler.run()
    compiler.waitUntilExit()
    guard compiler.terminationStatus == 0 else { throw AppControlTestError("Не удалось собрать тестовое приложение") }
    return executable
}

func runApplicationControlTests() throws {
    // Проверяем реальный путь пользовательского приложения. Временный
    // каталог macOS в /var имеет дополнительный псевдоним /private/var.
    let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ru.local.thermo.test." + UUID().uuidString)
    let identifier = "ru.local.thermo.fixture." + UUID().uuidString
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = try buildTestApp(in: directory, identifier: identifier)
    for force in [false, true] {
        let process = Process()
        process.executableURL = executable
        process.standardError = FileHandle.nullDevice
        process.arguments = force ? ["--refuse"] : []
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let pid = process.processIdentifier
        var fixture: NSRunningApplication?
        guard waitForTestApp({
            guard process.isRunning, let app = NSRunningApplication(processIdentifier: pid),
                  app.bundleIdentifier == identifier, app.isFinishedLaunching,
                  app.executableURL?.resolvingSymlinksInPath() == executable.resolvingSymlinksInPath()
            else { return false }
            fixture = app
            return true
        }), let fixture, let target = ApplicationTarget(fixture), target.key.pid == pid else {
            throw AppControlTestError("Макет приложения не распознан")
        }

        // Проверяем флаг ядра, а не только состояние кнопки в программе.
        func isBackground() -> Bool? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_start_tvsec == target.key.seconds, info.pbi_start_tvusec == target.key.micros
            else { return nil }
            return info.pbi_flags & UInt32(PROC_FLAG_EXT_DARWINBG) != 0
        }

        let sampler = ProcessorSampler()
        var live: ProcessorLoad?
        guard waitForTestApp({
            live = sampler.sample(apps: [target])?.processes.first(where: { $0.target == target })
            return live?.members.count == 1
        }), let live, let child = live.members.first, child.current?.pbi_ppid == UInt32(pid),
          target.owns(child) else { throw AppControlTestError("Не удалось сгруппировать приложение с помощником") }
        let control = ApplicationControl()
        try control.setLimit(25, for: target, members: live.members, only: child)
        guard control.limit(target) == 25, control.selectedProcess(target) == child,
              control.refresh([(target, live.members)]) else { throw AppControlTestError("Выбран другой процесс") }
        control.removeLimit(target)
        guard isBackground() == false, !control.isLowered(target) else {
            throw AppControlTestError("Неверный исходный приоритет макета")
        }
        try control.lower(target, members: live.members)
        guard isBackground() == true, control.isLowered(target),
              (child.current?.pbi_flags ?? 0) & UInt32(PROC_FLAG_EXT_DARWINBG) != 0 else {
            throw AppControlTestError("Фоновый приоритет не применён")
        }
        if force { control.restoreAll() } else { try control.restore(target) }
        guard isBackground() == false, !control.isLowered(target),
              (child.current?.pbi_flags ?? 0) & UInt32(PROC_FLAG_EXT_DARWINBG) == 0 else {
            throw AppControlTestError("Исходный приоритет не восстановлен")
        }
        let fake = ProcessKey(pid: pid, seconds: target.key.seconds - 1, micros: target.key.micros)
        do {
            try control.setLimit(50, for: target, members: [fake], only: fake)
            throw AppControlTestError("Ограничитель принял устаревшие данные")
        } catch is Failure {}
        try control.setLimit(force ? 25 : 50, for: target, members: [], only: force ? target.key : nil)
        guard control.limit(target) == (force ? 25 : 50), control.hasLimits,
              control.selectedProcess(target) == (force ? target.key : nil),
              control.refresh([(target, [])]) else {
            throw AppControlTestError("Состояние ограничителя не совпадает с выбором")
        }
        if !force { control.restoreAll() }
        try control.quit(target, force: force)
        guard !control.hasLimits else { throw AppControlTestError("Остались активные ограничения") }
        guard waitForTestApp({ !process.isRunning }),
              force ? process.terminationReason == .uncaughtSignal : process.terminationStatus == 0 else {
            throw AppControlTestError(force ? "Не завершён принудительно" : "Штатное завершение не сработало")
        }
    }
}
