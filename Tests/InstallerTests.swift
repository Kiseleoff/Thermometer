import Foundation

func runInstallerTests() throws {
    let ownHash = try IPC.currentHash()
    let plist = try Installer.plist(uid: getuid(), hash: ownHash)
    let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as! [String: Any]
    precondition(info["Label"] as? String == IPC.name)
    precondition(info["ProgramArguments"] as? [String] == [Installer.executable, String(getuid()), ownHash])
    precondition(info["MachServices"] as? [String:Bool] == [IPC.name:true])
    precondition(info["RunAtLoad"] == nil && info["KeepAlive"] == nil)
    precondition((try? Installer.plist(uid: 0, hash: ownHash)) == nil)
    precondition((try? IPC.requirement("test", identifier: IPC.name)) == nil)
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let script = try Installer.script(source: "/nonexistent/Термометр's 1.app/Contents/Helpers/ThermoControl", uid: getuid(), hash: ownHash)
    precondition(script.contains(helperFingerprint))
    for (arch, hash) in [("arm64", helperArmHash), ("x86_64", helperIntelHash)] {
        let requirement = try IPC.requirement(hash, identifier: IPC.name)
        precondition(script.contains("/usr/bin/codesign --verify --strict -a \(arch) -R '=\(requirement)'"))
    }
    #if arch(arm64)
    precondition(helperCodeHash == helperArmHash)
    #elseif arch(x86_64)
    precondition(helperCodeHash == helperIntelHash)
    #endif
    let checker = Process()
    checker.executableURL = URL(fileURLWithPath: "/bin/sh")
    checker.arguments = ["-n", "-c", script]
    try checker.run()
    checker.waitUntilExit()
    precondition(checker.terminationStatus == 0)
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
    compiler.arguments = ["-o", temporary.appendingPathComponent("check.scpt").path, "-e", Installer.applescript]
    try compiler.run()
    compiler.waitUntilExit()
    precondition(compiler.terminationStatus == 0)
    let client = Client()
    precondition(!client.connected)
    precondition((try? client.send(Request(config: Config()))) == nil)
}
