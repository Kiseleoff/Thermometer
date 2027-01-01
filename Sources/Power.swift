import Foundation

/// Вызывается последовательно одним помощником. Значения pmset 0/1/2 означают
/// автоматический режим, энергосбережение и высокую мощность соответственно.
final class PowerManager {
    private enum Failure: String, LocalizedError {
        case read = "Не удалось прочитать режимы питания Mac."
        case save = "Не удалось сохранить исходные режимы питания."
        case apply = "Не удалось включить энергосбережение."
        case restore = "Не удалось восстановить режимы питания. Проверьте раздел «Аккумулятор» в системных настройках."
        case conflict = "Режим питания изменён вне приложения. Ограничение отключено."
        var errorDescription: String? { rawValue }
    }

    private typealias Modes = [String: Int]
    private static let flags = ["-b", "-c"]
    private let journal: URL
    private let pmset: ([String]) throws -> String
    private var pending = false
    private var conflict = false
    private(set) var isLimited = false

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
        guard let output = try? pmset(["-g", "custom"]) else { throw Failure.read }
        var result: Modes = [:], source: String?
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasSuffix(":") {
                source = ["Battery Power:": "-b", "AC Power:": "-c"][text]
                continue
            }
            let parts = text.split(whereSeparator: \.isWhitespace)
            guard let flag = source, parts.first == "powermode" else { continue }
            guard parts.count == 2, let value = Int(parts[1]), (0...2).contains(value),
                  result[flag] == nil else { throw Failure.read }
            result[flag] = value
        }
        guard result.count == 2 else { throw Failure.read }
        return result
    }

    private func change(_ modes: Modes) throws {
        guard !modes.isEmpty else { return }
        var args: [String] = []
        for flag in Self.flags {
            if let value = modes[flag] { args += [flag, "powermode", String(value)] }
        }
        _ = try pmset(args)
        let actual = try readModes()
        guard modes.allSatisfy({ actual[$0.key] == $0.value }) else { throw Failure.apply }
    }

    private func savedModes() throws -> Modes? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: journal.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let size = attributes[.size] as? NSNumber, size.intValue <= 4096 else { throw Failure.restore }
        let saved = try PropertyListDecoder().decode(Modes.self, from: Data(contentsOf: journal))
        guard !saved.isEmpty, saved.allSatisfy({ Self.flags.contains($0.key) && [0, 2].contains($0.value) })
        else { throw Failure.restore }
        return saved
    }

    func recover() throws {
        isLimited = false
        pending = true
        do {
            if let saved = try savedModes() {
                let current = try readModes()
                // Уважаем последующие ручные изменения для каждого источника независимо.
                try change(saved.filter { current[$0.key] == 1 })
                try FileManager.default.removeItem(at: journal)
            }
            pending = false
        } catch { throw Failure.restore }
    }

    func setLimited(_ enabled: Bool) throws {
        guard enabled else {
            if pending { try recover() }
            isLimited = false
            conflict = false
            return
        }
        guard !conflict else { throw Failure.conflict }
        let current = try readModes()
        let changes = current.filter { $0.value != 1 }
        if isLimited {
            guard changes.isEmpty else {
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
                let data = try PropertyListEncoder().encode(changes)
                try data.write(to: journal, options: .atomic)
                pending = true
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
            } catch { throw Failure.save }
            do {
                try change(changes.mapValues { _ in 1 })
            } catch {
                try recover()
                throw Failure.apply
            }
        }
        isLimited = true
    }
}

