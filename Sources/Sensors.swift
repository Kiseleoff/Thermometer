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
            .trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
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
        return Self.decode(type, bytes)
    }

    static func decode(_ type: String, _ bytes: [UInt8]) -> Double? {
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
    var expectsGPU = true
    var writableFans = false

    // Отсутствие отдельного датчика графики и потеря ранее обнаруженного
    // датчика требуют разного поведения. Для ручного обдува нужны оба блока.
    var controlPeak: Double? {
        guard cpu != nil, !expectsGPU || gpu != nil else { return nil }
        return peak
    }

    var canControlFans: Bool {
        guard writableFans, controlPeak != nil, gpu != nil,
              let count = fanCount, (1...2).contains(count), fans.count == count else { return false }
        return fans.enumerated().allSatisfy { i, fan in
            guard fan.index == i, let rpm = fan.rpm, (0...20000).contains(rpm),
                  let low = fan.minimum, let high = fan.maximum, low >= 500, high > low,
                  high <= 10000, fan.mode == 0 || fan.mode == 1 else { return false }
            return true
        }
    }
}

/// Отделяем от чтения SMC, чтобы проверять наборы датчиков разных поколений
/// на одном Mac. Датчики батареи, памяти и корпуса в температуру чипа не входят.
struct TemperatureKeys {
    let cpu: [String]
    let gpu: [String]

    init(keys: Set<String>, brand: String, intel: Bool) {
        if intel {
            let die = keys.filter { key in
                guard key.utf8.count == 4, key.hasPrefix("TC") || key.hasPrefix("Tc") else { return false }
                guard let id = key.dropFirst(2).first else { return false }
                return id.isHexDigit && ["C", "c", "D", "d"].contains(String(key.suffix(1)))
            }
            cpu = (die.isEmpty ? keys.intersection(["TC0P", "TC1P", "TC0E", "TC0F"]) : die).sorted()
            let graphics = keys.intersection(["TG0D", "TG1D", "TG0d", "TG1d"])
            gpu = (graphics.isEmpty ? keys.intersection(["TG0P", "TG1P"]) : graphics).sorted()
            return
        }
        var cores = keys.filter { $0.hasPrefix("Tp") || $0.hasPrefix("Te") }
        var graphics = keys.filter { $0.hasPrefix("Tg") }
        // На M5 Pro/Max Tp1* описывают кластеры. На M2 это в том числе ядра.
        if brand.hasPrefix("Apple M5"), keys.isSuperset(of: ["Tp00","Tp0K","Tp0y"]) {
            cores = cores.filter { !$0.hasPrefix("Tp1") }
        }
        // Альтернативная раскладка M3. На других чипах Tf может описывать
        // посторонние узлы, поэтому одного совпадения префикса недостаточно.
        if brand.hasPrefix("Apple M3"), !cores.contains(where: { $0.hasPrefix("Tp") }),
           keys.isSuperset(of: ["Tf04", "Tf09", "Tf0A", "Tf0B"]) {
            cores.formUnion(keys.intersection(["Tf04","Tf09","Tf0A","Tf0B","Tf0D","Tf0E",
                                               "Tf44","Tf49","Tf4A","Tf4B","Tf4D","Tf4E"]))
            if graphics.isEmpty {
                graphics = keys.intersection(["Tf14","Tf18","Tf19","Tf1A","Tf24","Tf28","Tf29","Tf2A"])
            }
        }
        cpu = (cores.isEmpty ? keys.intersection(["TCMz", "TCMb"]) : cores).sorted()
        gpu = graphics.sorted()
    }

    static func hottest(_ keys: [String], read: (String) -> Double?) -> Double? {
        keys.compactMap { key -> Double? in
            guard let value = read(key), (5...125).contains(value) else { return nil }
            return value
        }.max()
    }
}

final class Sensors {
    private var connection: SMC?
    private var cpuKeys = [String]()
    private var gpuKeys = [String]()
    private var expectsGPU = false
    private var noFanKeys = false
    private var retryAfter = 0.0
    private let brand = hardwareString("machdep.cpu.brand_string")

    private func discover(_ smc: SMC) {
        let intel = brand.contains("Intel")
        var keys = Set<String>()
        var complete = false, hasFanKeys = false
        if let n = smc.number("#KEY").flatMap(Int.init(exactly:)), (1...16384).contains(n) {
            complete = true
            for index in 0..<UInt32(n) {
                guard let packet = smc.call(8, key: "    ", index: index) else {
                    complete = false
                    continue
                }
                guard packet[3] == 84 || packet[3] == 70 else { continue }
                let key = String(decoding: packet[0..<4].reversed(), as: UTF8.self)
                if key.hasPrefix("F0") || key == "FNum" { hasFanKeys = true }
                if key.hasPrefix("T") { keys.insert(key) }
            }
        }
        noFanKeys = complete && !hasFanKeys && brand.hasPrefix("Apple M")
        // На некоторых Intel перечисление недоступно, но ключи читаются напрямую.
        if !complete || keys.isEmpty {
            if intel {
                keys.formUnion(["TC0P","TC1P","TC0D","TC0E","TC0F","TG0D","TG1D","TG0P","TG1P"])
                for id in "0123456789ABCDEF" { keys.insert("TC\(id)C"); keys.insert("Tc\(id)c") }
            } else {
                keys.formUnion(["TCMz","TCMb","Tp01","Tp05","Tp09","Tp0D","Tp04","Tp0C","Tp00",
                                "Tp0K","Tp0y","Te05","Te0S","Tg05","Tg0D","Tg0K","Tg0L","Tg0f","Tg0j"])
            }
        }
        let temperatures = keys.filter { key in
            guard ["TC","Tc","TG","Tg","Tp","Te","Tf"].contains(String(key.prefix(2))),
                  let info = smc.info(key) else { return false }
            return (info.type == "flt" && info.size == 4) || (info.type == "sp78" && info.size == 2)
        }
        let selected = TemperatureKeys(keys: temperatures, brand: brand, intel: intel)
        cpuKeys = selected.cpu
        gpuKeys = selected.gpu
        expectsGPU = expectsGPU || !gpuKeys.isEmpty
    }

    func read() -> SensorReading {
        let now = ProcessInfo.processInfo.systemUptime
        if connection == nil && now >= retryAfter {
            if let opened = SMC() {
                discover(opened)
                connection = opened
            } else { retryAfter = now + 10 }
        }
        guard let smc = connection else {
            return SensorReading(cpu: nil, gpu: nil, fans: [], fanCount: nil)
        }
        let cpu = TemperatureKeys.hottest(cpuKeys, read: smc.number)
        let gpu = TemperatureKeys.hottest(gpuKeys, read: smc.number)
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
        // После сна переоткрываем контроллер. Если на этом Mac вообще нет
        // известных датчиков, не перебираем тысячи ключей каждые две секунды.
        if cpu == nil && gpu == nil {
            connection = nil
            retryAfter = now + (cpuKeys.isEmpty && gpuKeys.isEmpty ? 60 : 2)
        }
        let writable = brand.hasPrefix("Apple M") && (fanCount ?? 0) > 0 && FanController.supports(smc)
        return SensorReading(cpu: cpu, gpu: gpu, fans: fans, fanCount: fanCount ?? (noFanKeys ? 0 : nil),
                             expectsGPU: expectsGPU, writableFans: writable)
    }
}
