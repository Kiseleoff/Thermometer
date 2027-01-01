import Foundation
import Security

@objc(ThermoControlProtocol)
protocol ThermoControlProtocol {
    func ping(_ reply: @escaping (String) -> Void)
    func apply(_ data: Data, reply: @escaping (Data) -> Void)
}

enum IPC {
    static let name = "ru.local.thermo.control"
    static let version = "2"
    static let appID = "ru.local.thermo"
    static let invalid = Failure("Не удалось проверить подпись программы или помощника.")
    static let disconnected = Failure("Нет связи с системным помощником. Проверьте его доступ в настройках Mac.")

    static func requirement(_ hash: String, identifier: String) throws -> String {
        guard [name, appID].contains(identifier), hash.utf8.count == 40,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw invalid
        }
        let text = "identifier \"\(identifier)\" and cdhash H\"\(hash)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(rawValue: 0), &requirement) == errSecSuccess,
              requirement != nil else { throw invalid }
        return text
    }

    static func currentHash() throws -> String {
        let flags = SecCSFlags(rawValue: 0)
        var code: SecCode?
        var metadata: CFDictionary?
        var executable: SecStaticCode?
        guard SecCodeCopySelf(flags, &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, flags, &executable) == errSecSuccess, let executable,
              SecCodeCopySigningInformation(executable, SecCSFlags(rawValue: kSecCSSigningInformation), &metadata) == errSecSuccess,
              let info = metadata as? [String: Any],
              let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else { throw invalid }
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}
