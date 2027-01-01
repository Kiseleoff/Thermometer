import AppKit
import Darwin

// Разрешаем только самостоятельные приложения текущего пользователя.
// Фоновые службы, Finder и сам «Термометр» не получают кнопок управления.
struct ApplicationTarget: Hashable {
    let key: ProcessKey
    let name: String
    let identifier: String
    let bundle: String

    init?(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular, app.isFinishedLaunching, !app.isTerminated,
              let id = app.bundleIdentifier, !id.isEmpty,
              !["ru.local.thermo", "com.apple.finder", "com.apple.loginwindow",
                "com.apple.dock", "com.apple.systemuiserver"].contains(id.lowercased()),
              let url = app.bundleURL, url.pathExtension == "app",
              !url.path.hasPrefix("/System/Library/"), !url.path.hasPrefix("/Library/SystemExtensions/"),
              let key = ProcessKey.read(app.processIdentifier) else { return nil }
        self.key = key
        identifier = id
        bundle = url.resolvingSymlinksInPath().path
        name = app.localizedName ?? url.deletingPathExtension().lastPathComponent
    }

    var running: NSRunningApplication? {
        guard let app = NSRunningApplication(processIdentifier: key.pid),
              let other = Self(app), other.key == key, other.identifier == identifier,
              other.bundle == bundle else { return nil }
        return app
    }

    // Консольные команды из Терминала и сторонние задачи не принадлежат
    // пакету программы. Учитываем только её собственные дочерние процессы.
    func owns(_ member: ProcessKey) -> Bool {
        guard member != key, member.current != nil,
              ProcessKey.executable(member.pid)?.hasPrefix(bundle + "/Contents/") == true else { return false }
        var child = member.pid
        for _ in 0..<12 {
            guard let b = ProcessKey.info(child), b.pbi_ppid > 1, b.pbi_ppid <= UInt32(Int32.max) else { return false }
            child = Int32(b.pbi_ppid)
            if child == key.pid { return key.current != nil }
        }
        return false
    }
}

// Никаких запросов к привилегированному помощнику. Переключаем штатный
// фоновый приоритет и отслеживаем только изменения, внесённые нами.
final class ApplicationControl {
    private var changed: [ProcessKey: Set<ProcessKey>] = [:]
    private var brakes: [ProcessKey: CPUBrake] = [:]
    private var selected = [ProcessKey: ProcessKey]()
    var hasLimits: Bool { !brakes.isEmpty }

    func limit(_ target: ApplicationTarget) -> Int? { brakes[target.key]?.percent }

    func selectedProcess(_ target: ApplicationTarget) -> ProcessKey? { selected[target.key] }

    func setLimit(_ percent: Int, for target: ApplicationTarget, members: [ProcessKey],
                  only: ProcessKey? = nil) throws {
        guard target.running != nil else { throw stale }
        if let only, only != target.key {
            guard members.contains(only), target.owns(only) else { throw stale }
        }
        let keys = only.map { [$0] } ?? ([target.key] + members.filter(target.owns))
        removeLimit(target)
        brakes[target.key] = try CPUBrake(keys: keys, percent: percent)
        selected[target.key] = only
    }

    func removeLimit(_ target: ApplicationTarget) {
        selected.removeValue(forKey: target.key)
        brakes.removeValue(forKey: target.key)?.stop()
    }

    private let external = UInt32(PROC_FLAG_EXT_DARWINBG)
    private let background = UInt32(PROC_FLAG_DARWINBG | PROC_FLAG_EXT_DARWINBG)
    private let stale = Failure("Приложение уже закрылось или перезапустилось. Выберите его заново.")
    private let denied = Failure("macOS не разрешила изменить приоритет этого приложения.")

    func isLowered(_ target: ApplicationTarget) -> Bool { changed[target.key] != nil }

    private func reduce(_ key: ProcessKey) -> Bool {
        guard let info = key.current, info.pbi_flags & background == 0,
              setpriority(PRIO_DARWIN_PROCESS, UInt32(key.pid), PRIO_DARWIN_BG) == 0 else { return false }
        return (key.current?.pbi_flags ?? 0) & external != 0
    }

    func lower(_ target: ApplicationTarget, members: [ProcessKey]) throws {
        guard target.running != nil else { throw stale }
        if isLowered(target) { return }
        guard let b = target.key.current else { throw stale }
        guard b.pbi_flags & background == 0 else {
            throw Failure("Приложение уже работает с фоновым приоритетом.")
        }
        guard reduce(target.key) else { throw denied }
        changed[target.key] = [target.key]
        addMembers(target, members: members)
    }

    private func addMembers(_ target: ApplicationTarget, members: [ProcessKey]) {
        for member in members where changed[target.key]?.contains(member) == false {
            guard target.owns(member), reduce(member) else { continue }
            changed[target.key]?.insert(member)
        }
    }

    // Следим за новыми вспомогательными процессами и убираем завершившиеся.
    func refresh(_ groups: [(ApplicationTarget, [ProcessKey])]) -> Bool {
        var interrupted = false
        for (root, worker) in Array(brakes) {
            guard root.current != nil, (selected[root] ?? root).current != nil else {
                selected.removeValue(forKey: root)
                brakes.removeValue(forKey: root)?.stop()
                continue
            }
            guard worker.isRunning else {
                selected.removeValue(forKey: root)
                brakes.removeValue(forKey: root)?.stop()
                interrupted = true
                continue
            }
            if selected[root] != nil { continue }
            // Появились новые процессы приложения, например вкладка браузера.
            if let (target, members) = groups.first(where: { $0.0.key == root }),
               members.contains(where: { !worker.keys.contains($0) && $0.current != nil }) {
                do { try setLimit(worker.percent, for: target, members: members) }
                catch { interrupted = true }
            }
        }
        for key in Array(changed.keys) {
            guard let b = key.current, b.pbi_flags & external != 0 else {
                release(key)
                continue
            }
            changed[key] = changed[key]?.filter { $0.current != nil }
            if let (target, members) = groups.first(where: { $0.0.key == key }), target.running != nil {
                addMembers(target, members: members)
            }
        }
        return !interrupted
    }

    private func release(_ root: ProcessKey) {
        guard let members = changed.removeValue(forKey: root) else { return }
        for member in members {
            guard let b = member.current, b.pbi_flags & external != 0 else { continue }
            if setpriority(PRIO_DARWIN_PROCESS, UInt32(member.pid), 0) != 0 ||
                (member.current?.pbi_flags ?? 0) & external != 0 {
                if member.current != nil { changed[root, default: []].insert(member) }
            }
        }
    }

    func restore(_ target: ApplicationTarget) throws {
        release(target.key)
        if isLowered(target) { throw Failure("Не удалось полностью вернуть обычный приоритет. Попробуйте ещё раз.") }
    }

    func restoreAll() {
        for worker in brakes.values { worker.stop() }
        brakes.removeAll()
        selected.removeAll()
        for root in Array(changed.keys) { release(root) }
    }

    func quit(_ target: ApplicationTarget, force: Bool) throws {
        guard let app = target.running else { throw stale }
        removeLimit(target)
        if isLowered(target) { try? restore(target) }
        guard force ? app.forceTerminate() : app.terminate() else {
            throw Failure("macOS отклонила запрос на завершение приложения.")
        }
    }
}
