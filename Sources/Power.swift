import Foundation

/// Один экземпляр на последовательную очередь. Чтение доступно без прав администратора.
final class PowerManager {
    private enum Failure: String, LocalizedError {
        case read = "Не удалось подтвердить поддержку энергосбережения на этом Mac."
        case save = "Не удалось сохранить исходные режимы питания."
        case apply = "Не удалось включить энергосбережение."
        case restore = "Не удалось восстановить режимы питания. Проверьте раздел «Аккумулятор» или «Энергия» в системных настройках."
        case conflict = "Режим питания изменён вне приложения. Ограничение отключено."
        var errorDescription: String? { rawValue }
    }

    private typealias Modes = [String: Int]
    // pmset показывает трёхпозиционный режим только на моделях с высокой мощностью.
    // В обоих форматах 1 означает энергосбережение.
    private enum Key: String, Codable {
        case mode = "powermode"
        case low = "lowpowermode"

        func accepts(_ value: Int) -> Bool {
            value == 0 || value == 1 || (self == .mode && value == 2)
        }
    }

    private struct Profile: Codable, Equatable {
        let key: Key
        let hasBattery: Bool
    }

    private struct Saved: Codable {
        let profile: Profile
        let originals: Modes
    }

    private static let flags = ["-b", "-c"]
    private let journal: URL
    private let pmset: ([String]) throws -> String
    private var pending = false
    private var conflict = false
    private var active: Profile?
    var isLimited: Bool { active != nil }

    convenience init() {
        self.init(journal: URL(fileURLWithPath: "/private/var/db/ru.local.thermo.power.plist"),
                  pmset: Self.runPMSet)
    }

    // В тестах обе зависимости заменяются и не требуют системных прав.
    init(journal: URL, pmset: @escaping ([String]) throws -> String) {
        self.journal = journal
        self.pmset = pmset
    }

    private static func runPMSet(_ args: [String]) throws -> String {
        let task = Process(), pipe = Pipe(), done = DispatchSemaphore(value: 0)
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = args
        task.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = pipe
        task.terminationHandler = { _ in done.signal() }
        try task.run()
        guard done.wait(timeout: .now() + 3) == .success else {
            if task.isRunning { task.terminate() }
            throw Failure.read
        }
        guard task.terminationStatus == 0 else { throw Failure.read }
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    func readModes() throws -> [String: Int] {
        try readProfile().modes
    }

    private func readProfile() throws -> (profile: Profile, modes: Modes) {
        // Сохранённая настройка сама по себе не подтверждает наличие функции.
        // В списке возможностей она называется lowpowermode при обоих форматах.
        guard let capabilities = try? pmset(["-g", "cap"]) else { throw Failure.read }
        let features = capabilities.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard let header = features.first,
              let activeSource = ["Capabilities for AC Power:": "-c",
                                  "Capabilities for Battery Power:": "-b"][header],
              !features.dropFirst().contains(where: { $0.hasSuffix(":") }),
              features.contains("lowpowermode"),
              let output = try? pmset(["-g", "custom"]) else { throw Failure.read }
        var result: Modes = [:], source: String?, key: Key?
        var sources = Set<String>()
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasSuffix(":") {
                guard let flag = ["Battery Power:": "-b", "AC Power:": "-c"][text],
                      sources.insert(flag).inserted else { throw Failure.read }
                source = flag
                continue
            }
            let parts = text.split(whereSeparator: \.isWhitespace)
            guard let name = parts.first, let setting = Key(rawValue: String(name)) else { continue }
            guard let flag = source, key == nil || key == setting, result[flag] == nil,
                  parts.count == 2, parts[1].count == 1, let value = Int(parts[1]),
                  setting.accepts(value) else { throw Failure.read }
            key = setting
            result[flag] = value
        }
        // На настольном Mac достаточно профиля сети. У ноутбука проверяем оба.
        guard let key, result["-c"] != nil, result[activeSource] != nil,
              (key == .mode) == features.contains("highpowermode"),
              result.count == sources.count else { throw Failure.read }
        return (Profile(key: key, hasBattery: sources.contains("-b")), result)
    }

    private func change(_ modes: Modes, profile: Profile) throws {
        guard !modes.isEmpty else { return }
        var args: [String] = []
        for flag in Self.flags {
            if let value = modes[flag] { args += [flag, profile.key.rawValue, String(value)] }
        }
        _ = try pmset(args)
        let actual = try readProfile()
        guard actual.profile == profile,
              modes.allSatisfy({ actual.modes[$0.key] == $0.value }) else { throw Failure.apply }
    }

    private func savedModes() throws -> Saved? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: journal.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let size = attributes[.size] as? NSNumber, size.intValue <= 4096 else { throw Failure.restore }
        let data = try Data(contentsOf: journal)
        let decoder = PropertyListDecoder()
        let saved: Saved
        if let legacy = try? decoder.decode(Modes.self, from: data) {
            // Версия 1.7 работала только на ноутбуках с powermode.
            saved = Saved(profile: Profile(key: .mode, hasBattery: true), originals: legacy)
        } else {
            saved = try decoder.decode(Saved.self, from: data)
        }
        guard !saved.originals.isEmpty, saved.originals.allSatisfy({ flag, value in
            (flag == "-c" || (flag == "-b" && saved.profile.hasBattery)) &&
                value != 1 && saved.profile.key.accepts(value)
        }) else { throw Failure.restore }
        return saved
    }

    func recover() throws {
        active = nil
        pending = true
        do {
            if let saved = try savedModes() {
                let current = try readProfile()
                guard current.profile == saved.profile else { throw Failure.restore }
                // Уважаем последующие ручные изменения для каждого источника независимо.
                try change(saved.originals.filter { current.modes[$0.key] == 1 }, profile: saved.profile)
                try FileManager.default.removeItem(at: journal)
            }
            pending = false
        } catch { throw Failure.restore }
    }

    func setLimited(_ enabled: Bool) throws {
        guard enabled else {
            if pending { try recover() }
            active = nil
            conflict = false
            return
        }
        guard !conflict else { throw Failure.conflict }
        let (profile, current) = try readProfile()
        let changes = current.filter { $0.value != 1 }
        if let active {
            guard profile == active, changes.isEmpty else {
                conflict = true
                try recover()
                throw Failure.conflict
            }
            return
        }
        guard !pending else { throw Failure.restore }
        if !changes.isEmpty {
            // До первого вызова pmset на запись сохраняем только изменяемые источники.
            do {
                guard try savedModes() == nil else { throw Failure.restore }
                let data = try PropertyListEncoder().encode(Saved(profile: profile, originals: changes))
                try data.write(to: journal, options: .atomic)
                pending = true
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
            } catch { throw Failure.save }
            do {
                try change(changes.mapValues { _ in 1 }, profile: profile)
            } catch {
                try recover()
                throw Failure.apply
            }
        }
        active = profile
    }
}

