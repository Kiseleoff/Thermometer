import AppKit
import Darwin

struct Problem: LocalizedError {
    let detail: String
    init(_ detail: String) { self.detail = detail }
    var errorDescription: String? { detail }
}

let fm = FileManager.default
let target = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Термометр.app")
let here = Bundle.main
let test = CommandLine.arguments.contains("--verify-only")
let release = "e71effdab129cd6d55f2ef60a9c998b5214a5b87"
let previous = "44029ee0b117616db5f74cb77cc72d6474884ea3"
func run(_ tool: String, _ arguments: [String]) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: tool)
    task.arguments = arguments
    try task.run()
    task.waitUntilExit()
    if task.terminationStatus != 0 { throw Problem("Операция не завершена. Проверьте подтверждение macOS и повторите установку.") }
}
func verify(_ url: URL, _ hash: String) throws {
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R",
        "=identifier \"ru.local.thermo\" and cdhash H\"" + hash + "\"", url.path])
}
func executable(_ url: URL) -> String { url.appendingPathComponent("Contents/MacOS/Thermo").path }

func update() throws {
    guard let package = here.url(forResource: "Update", withExtension: "zip") else {
        throw Problem("Не найден пакет обновления.")
    }
    let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: staging, withIntermediateDirectories: false)
    let fresh = staging.appendingPathComponent("Термометр.app")
    var exchanged = false
    defer { if !exchanged { try? fm.removeItem(at: staging) } }
    try run("/usr/bin/ditto", ["-x", "-k", package.path, staging.path])
    try verify(fresh, release)
    if test { print("Пакет обновления и вложенные подписи проверены."); return }
    if (try? verify(target, release)) != nil {
        try run(executable(target), ["--install-control"])
        try run("/usr/bin/open", [target.path])
        return
    }
    try verify(target, previous)
    try run(executable(fresh), ["--install-control"])
    let instances = NSRunningApplication.runningApplications(withBundleIdentifier: "ru.local.thermo").filter {
        $0.bundleURL?.standardizedFileURL.path == target.standardizedFileURL.path && !$0.isTerminated
    }
    for app in instances { _ = app.terminate() }
    let end = Date().addingTimeInterval(12)
    while instances.contains(where: { !$0.isTerminated }) && Date() < end {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    guard !instances.contains(where: { !$0.isTerminated }) else {
        throw Problem("Закройте «Термометр» через меню температуры и запустите обновление ещё раз.")
    }
    try verify(target, previous)
    guard renamex_np(target.appendingPathComponent("Contents").path, fresh.appendingPathComponent("Contents").path, UInt32(RENAME_SWAP)) == 0 else {
        throw Problem("Не удалось заменить программу. Запустите обновление ещё раз.")
    }
    exchanged = true
    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
    try verify(target, release)
    try run(executable(target), ["--check-control"])
    try run("/usr/bin/open", [target.path])
    try fm.trashItem(at: fresh, resultingItemURL: nil)
    exchanged = false
}
do {
    try update()
} catch {
    if test { print(error); exit(1) }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "Проверьте обновление «Термометра»"
    alert.informativeText = error.localizedDescription
    alert.runModal()
    exit(1)
}
