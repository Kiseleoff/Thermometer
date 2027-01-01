import Foundation
import IOKit

/// Используйте один экземпляр на последовательную очередь.
final class SMC {
    let handle: io_connect_t
    private(set) var writeDiagnostic = ""
    private var metadata = [String: (type: String, size: Int, attributes: UInt8)]()

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
        handle = connection
    }

    deinit { IOServiceClose(handle) }

    // Пакет AppleSMC имеет фиксированную длину и выравнивание полей по ABI C.
    // Явные смещения не зависят от того, как Swift разместит поля структуры.
    func call(_ command: UInt8, key: String, size: Int = 0, index: UInt32 = 0,
              bytes: [UInt8] = []) -> [UInt8]? {
        guard key.utf8.count == 4, (0...32).contains(size), bytes.count <= size else { return nil }
        var request = [UInt8](repeating: 0, count: 80)
        var reply = request
        request[0..<4] = ArraySlice(key.utf8.reversed())
        request[28] = UInt8(size)
        request[42] = command
        withUnsafeBytes(of: index.littleEndian) { request[44..<48] = ArraySlice($0) }
        request[48..<(48 + bytes.count)] = ArraySlice(bytes)
        var length = reply.count
        let kr = request.withUnsafeBytes { input in
            reply.withUnsafeMutableBytes { output in
                IOConnectCallStructMethod(handle, 2, input.baseAddress, input.count, output.baseAddress, &length)
            }
        }
        if command == 6 {
            writeDiagnostic = String(format: "0x%08x, %d байт, ответ %d", kr, length, reply[40])
        }
        guard kr == KERN_SUCCESS, length == reply.count, reply[40] == 0 else { return nil }
        return reply
    }

    func info(_ key: String) -> (type: String, size: Int, attributes: UInt8)? {
        if let result = metadata[key] { return result }
        guard let packet = call(9, key: key) else { return nil }
        let size = Int(packet[28]) | (Int(packet[29]) << 8)
        guard (1...32).contains(size), packet[30] == 0, packet[31] == 0 else { return nil }
        let type = String(decoding: packet[32..<36].reversed(), as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        let result = (type, size, packet[36])
        metadata[key] = result
        return result
    }

    func read(_ key: String) -> (type: String, data: [UInt8])? {
        guard let spec = info(key), let packet = call(5, key: key, size: spec.size) else { return nil }
        return (spec.type, Array(packet[48..<(48 + spec.size)]))
    }

    func number(_ key: String) -> Double? {
        guard let (type, bytes) = read(key) else { return nil }
        switch (type, bytes.count) {
        case ("flt", 4):
            let bits = bytes.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let value = Float(bitPattern: bits)
            return value.isFinite ? Double(value) : nil
        case ("ui8", 1), ("flag", 1), ("ui16", 2), ("ui32", 4):
            return Double(bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        case ("fpe2", 2):
            return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) / 4
        case ("sp78", 2):
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256
        default:
            return nil
        }
    }
}

struct FanReading {
    let index: Int
    let rpm: Double?
    let minimum: Double?
    let maximum: Double?
    let target: Double?
    let mode: Int?
}

struct SensorReading {
    /// Максимальная температура среди датчиков соответствующего блока, в °C.
    let cpu: Double?
    let gpu: Double?
    let fans: [FanReading]
    let fanCount: Int?
}

final class Sensors {
    private var connection: SMC?
    private var cpuKeys = [String]()
    private var gpuKeys = [String]()

    // Перечень ключей читается при открытии соединения. Показания не кешируются.
    private func discover(_ smc: SMC) {
        cpuKeys.removeAll()
        gpuKeys.removeAll()
        guard let count = smc.number("#KEY"), (1...16384).contains(count) else { return }
        for index in 0..<UInt32(count) {
            guard let packet = smc.call(8, key: "    ", index: index), packet[3] == 84 else { continue }
            let key = String(decoding: packet[0..<4].reversed(), as: UTF8.self)
            if key.hasPrefix("Tp") || key.hasPrefix("Te") {
                if smc.info(key)?.type == "flt" { cpuKeys.append(key) }
            } else if key.hasPrefix("Tg"), smc.info(key)?.type == "flt" {
                gpuKeys.append(key)
            }
        }
        // У M5 Max Tp0* - датчики ядер, Tp1* - общие датчики кластеров.
        if cpuKeys.contains("Tp00"), cpuKeys.contains("Tp0K"), cpuKeys.contains("Tp0y") {
            cpuKeys = cpuKeys.filter { $0.hasPrefix("Tp0") }
        }
    }

    private func hottest(_ keys: [String], _ smc: SMC) -> Double? {
        var peak: Double?
        for key in keys {
            guard let value = smc.number(key), (5...125).contains(value) else { continue }
            if value > (peak ?? 0) { peak = value }
        }
        return peak
    }

    func read() -> SensorReading {
        if connection == nil, let opened = SMC() {
            discover(opened)
            connection = opened
        }
        guard let smc = connection else {
            return SensorReading(cpu: nil, gpu: nil, fans: [], fanCount: nil)
        }
        let cpu = hottest(cpuKeys, smc)
        let gpu = hottest(gpuKeys, smc)
        let fanCount = smc.number("FNum").flatMap { (0...10).contains($0) ? Int(exactly: $0) : nil }
        let fans = (0..<(fanCount ?? 0)).map { index -> FanReading in
            let prefix = "F\(index)"
            func speed(_ suffix: String) -> Double? {
                guard let value = smc.number(prefix + suffix), (0...20000).contains(value) else { return nil }
                return value
            }
            let mode = smc.number(prefix + "md") ?? smc.number(prefix + "Md")
            return FanReading(index: index, rpm: speed("Ac"), minimum: speed("Mn"),
                              maximum: speed("Mx"), target: speed("Tg"), mode: mode.flatMap(Int.init(exactly:)))
        }
        // При потере связи после сна заново откроем контроллер на следующем опросе.
        if cpu == nil && gpu == nil { connection = nil }
        return SensorReading(cpu: cpu, gpu: gpu, fans: fans, fanCount: fanCount)
    }
}
