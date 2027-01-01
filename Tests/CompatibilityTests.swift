import Foundation

func runCompatibilityTests() throws {
    // Фиксированные форматы Intel, числа с плавающей точкой и маркеры ошибок SMC.
    precondition(SMC.decode("sp78", [0x43, 0x80]) == 67.5)
    precondition(SMC.decode("sp78", [0xff, 0x80]) == -0.5)
    precondition(SMC.decode("fpe2", [0x1f, 0x40]) == 2000)
    precondition(SMC.decode("flt", [0, 0, 0x82, 0x42]) == 65)
    precondition(SMC.decode("flt", [0, 0, 0x80, 0x7f]) == nil)
    precondition(SMC.decode("sp78", [0x43]) == nil)

    let intel = TemperatureKeys(keys: ["TC0P","TC0D","TC1C","Tc0c","TG0D","TG0P","TH0P","TB0T","Tp01"],
                                brand: "Intel Core i7", intel: true)
    precondition(intel.cpu == ["TC0D","TC1C","Tc0c"] && intel.gpu == ["TG0D"])
    let older = TemperatureKeys(keys: ["TC0P", "TB0T"], brand: "Intel", intel: true)
    precondition(older.cpu == ["TC0P"] && older.gpu.isEmpty)
    let layouts: [(String, [String], [String])] = [
        ("M1", ["Tp01","Tp0T"], ["Tg05"]),
        ("M2", ["Tp09","Tp1h"], ["Tg0j"]),
        ("M3", ["Tp04","Te05"], ["Tg04"]),
        ("M3 Pro", ["Tf04","Tf09","Tf0A","Tf0B","Te0S"], ["Tf14"]),
        ("M4", ["Te05","Tp01"], ["Tg0G"]),
        ("M5 Max", ["Tp00","Tp0K","Tp0y"], ["Tg08"])
    ]
    for (chip, cpu, gpu) in layouts {
        var keys = Set(cpu + gpu + ["TB0T", "TCHP", "TCMb", "Ta00", "Tf06"])
        if chip == "M5 Max" { keys.insert("Tp1E") }
        let map = TemperatureKeys(keys: keys, brand: "Apple " + chip, intel: false)
        precondition(map.cpu == cpu.sorted() && map.gpu == gpu.sorted())
    }
    let unknown = TemperatureKeys(keys: ["TB0T","Tf06","Ta00"], brand: "Apple", intel: false)
    precondition(unknown.cpu.isEmpty && unknown.gpu.isEmpty)
    let readings: [String: Double] = ["A": 0, "B": 127, "C": 73.1, "D": .nan, "E": 68]
    precondition(TemperatureKeys.hottest(Array(readings.keys)) { readings[$0] } == 73.1)

    let fan = FanReading(index: 0, rpm: 2399, minimum: 1350, maximum: 5349, target: 2399, mode: 0)
    let desktop = SensorReading(cpu: 83, gpu: 62, fans: [fan], fanCount: 1, writableFans: true)
    let air = SensorReading(cpu: 84, gpu: 61, fans: [], fanCount: 0)
    let passive = SensorReading(cpu: 84, gpu: nil, fans: [], fanCount: 0, expectsGPU: false)
    let lost = SensorReading(cpu: 90, gpu: nil, fans: [fan], fanCount: 1, writableFans: true)
    let readOnly = SensorReading(cpu: 82, gpu: nil, fans: [fan], fanCount: 1, expectsGPU: false)
    let missing = SensorReading(cpu: nil, gpu: 73, fans: [fan], fanCount: 1, writableFans: true)
    precondition(MacControls(desktop, powerSupported: true).actions == HeatAction.allCases)
    precondition(MacControls(desktop, powerSupported: false).actions == [.cool])
    precondition(MacControls(air, powerSupported: true).actions == [.slow])
    precondition(MacControls(air, powerSupported: false).actions.isEmpty)
    precondition(MacControls(readOnly, powerSupported: true).actions == [.slow])
    precondition(!MacControls(lost, powerSupported: true).available)
    precondition(!MacControls(missing, powerSupported: true).available && missing.peak == 73)
    precondition(!MacControls(nil, powerSupported: true).available)

    let registers = FakeFanRegisters(count: 1, suffix: "Md")
    let power = FakePower()
    power.setting = "lowpowermode"
    power.charger = 0
    var sample = air
    let journal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: journal) }
    let controller = Controller(fans: FanController(testing: registers),
                                power: PowerManager(journal: journal, pmset: power.run),
                                read: { sample }, thermal: { .nominal })
    let both = Request(config: Config(enabled: true, threshold: 81, action: .both))
    let slow = Request(config: Config(enabled: true, threshold: 81, action: .slow))
    for value in [air, passive, readOnly, lost, missing] {
        sample = value
        precondition((try? controller.apply(both)) == nil && registers.writes.isEmpty && power.writes.isEmpty)
    }
    for value in [air, passive, readOnly] {
        sample = value
        let result = try controller.apply(slow)
        precondition(result.limited && !result.forced && registers.writes.isEmpty)
        precondition(power.charger == 1 && power.battery == 1)
        try controller.reset()
        precondition(power.charger == 0 && power.battery == 0)
    }
    sample = desktop
    power.hasBattery = false
    power.writes = []
    let active = try controller.apply(both)
    precondition(active.forced && active.limited && registers.values["F0Tg"] == 5349)
    precondition(power.writes == [["-c","lowpowermode","1"]])
    sample = lost
    precondition((try? controller.apply(both)) == nil)
    try controller.reset()
    precondition(registers.values["F0Md"] == 0 && power.charger == 0)
    precondition(power.writes.last == ["-c","lowpowermode","0"])
}
