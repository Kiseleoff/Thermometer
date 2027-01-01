import Foundation

/// Системный диалог используется только для установки, обновления или удаления.
/// При обычном запуске пароль и сценарий установки вообще не запрашиваются.
enum Installer {
    static let executable = "/Library/PrivilegedHelperTools/" + IPC.name
    static let definition = "/Library/LaunchDaemons/" + IPC.name + ".plist"
    static var exists: Bool { FileManager.default.fileExists(atPath: definition) }
    static var isCurrent: Bool {
        guard let appHash = try? IPC.currentHash(), let data = try? Data(contentsOf: URL(fileURLWithPath: definition)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let params = plist["ProgramArguments"] as? [String],
              params == [executable, String(getuid()), appHash],
              FileManager.default.isExecutableFile(atPath: executable) else { return false }
        return true
    }

    static func plist(uid: uid_t, hash: String) throws -> Data {
        guard uid != 0 else { throw IPC.invalid }
        _ = try IPC.requirement(hash, identifier: IPC.appID)
        let contents: [String: Any] = [
            "Label": IPC.name,
            "ProgramArguments": [executable, String(uid), hash],
            "MachServices": [IPC.name: true],
            "AssociatedBundleIdentifiers": [IPC.appID],
            "ExitTimeOut": 15,
            "ProcessType": "Adaptive",
        ]
        return try PropertyListSerialization.data(fromPropertyList: contents, format: .xml, options: 0)
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func script(source: String, uid: uid_t, hash: String) throws -> String {
        let encoded = try plist(uid: uid, hash: hash).base64EncodedString()
        // Универсальная программа подписана отдельно для каждой архитектуры.
        let arm = try IPC.requirement(helperArmHash, identifier: IPC.name)
        let intel = try IPC.requirement(helperIntelHash, identifier: IPC.name)
        guard helperFingerprint.count == 64 && helperFingerprint.allSatisfy(\.isHexDigit) else { throw IPC.invalid }
        // Копируем файл во временный каталог root перед проверкой. Из каталога
        // пользователя с повышенными правами ничего не запускается.
        return """
        set -eu
        umask 077
        d=$(/usr/bin/mktemp -d /private/var/run/thermo-install.XXXXXXXX)
        trap '/bin/rm -f "$d/control" "$d/job.plist"; /bin/rmdir "$d"' EXIT
        /bin/cat \(quote(source)) > "$d/control"
        digest=$(/usr/bin/env -i PATH=/usr/bin:/bin /usr/bin/shasum -a 256 "$d/control" | /usr/bin/cut -d ' ' -f 1)
        test "$digest" = \(quote(helperFingerprint))
        /bin/chmod 700 "$d/control"
        /usr/bin/codesign --verify --strict -a arm64 -R \(quote("=" + arm)) "$d/control"
        /usr/bin/codesign --verify --strict -a x86_64 -R \(quote("=" + intel)) "$d/control"
        /usr/bin/printf '%s' \(quote(encoded)) | /usr/bin/base64 -D > "$d/job.plist"
        /usr/bin/plutil -lint "$d/job.plist" >/dev/null
        test ! -L \(executable)
        test ! -L \(definition)
        if /bin/launchctl print system/\(IPC.name) >/dev/null 2>&1; then
          /bin/launchctl bootout system/\(IPC.name)
          for i in 1 2 3 4 5; do
            if ! /bin/launchctl print system/\(IPC.name) >/dev/null 2>&1; then break; fi
            /bin/sleep 1
          done
        fi
        /usr/bin/install -o root -g wheel -m 755 "$d/control" \(executable)
        /usr/bin/install -o root -g wheel -m 644 "$d/job.plist" \(definition)
        /bin/launchctl bootstrap system \(definition)
        """
    }

    static let applescript = """
    on run argv
        do shell script (item 1 of argv) with administrator privileges with prompt (item 2 of argv)
    end run
    """

    private static func authorize(_ command: String, _ prompt: String) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", applescript, command, prompt]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        task.standardError = errors
        try task.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            NSLog("Термометр, изменение службы: %@", String(decoding: data.prefix(600), as: UTF8.self))
            throw Failure("Установка или удаление помощника не завершены. Проверьте разрешение macOS.")
        }
    }

    static func install() throws {
        guard Bundle.main.bundleIdentifier == IPC.appID, getuid() != 0 else { throw IPC.invalid }
        let controls = MacControls(Sensors().read(), powerSupported: (try? PowerManager().readModes()) != nil)
        guard controls.available else {
            throw Failure("На этом Mac сейчас доступен только мониторинг. Устанавливать помощник не требуется.")
        }
        let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ThermoControl").path
        let command = try script(source: source, uid: getuid(), hash: IPC.currentHash())
        try authorize(command, "Термометр установит системный помощник для управления охлаждением или питанием. Подтвердите установку один раз. Пароль не сохраняется.")
        try check()
    }

    static func check() throws {
        let probe = Client()
        try probe.start()
    }

    static func uninstall() throws {
        let command = """
        set -eu
        if /bin/launchctl print system/\(IPC.name) >/dev/null 2>&1; then
          /bin/launchctl bootout system/\(IPC.name)
        fi
        /bin/rm -f \(definition) \(executable)
        """
        try authorize(command, "Удалить системный помощник «Термометра»? Показ температуры продолжит работать.")
    }
}
