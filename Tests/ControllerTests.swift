import Foundation

func testController() throws {
    let mockFans = FakeFanRegisters()
    let mockPower = FakePower()
    let journal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: journal) }
    var now: Double = 0, temp: Double? = 80
    var heat = ProcessInfo.ThermalState.nominal
    let controller = Controller(fans: FanController(testing: mockFans),
                                power: PowerManager(journal: journal, pmset: mockPower.run),
                                read: {
        SensorReading(cpu: 56, gpu: temp, fans: (0..<2).map {
            FanReading(index: $0, rpm: 5200, minimum: 1350, maximum: 5700, target: 5200, mode: 0)
        }, fanCount: 2, writableFans: true)
    }, now: { now }, thermal: { heat })
    for percent in [-1, 101] {
        do {
            _ = try controller.apply(Request(config: Config(profile: .manual, manualPercent: percent)))
            preconditionFailure("Принята скорость за пределами рабочего диапазона.")
        } catch { precondition(mockFans.writes.isEmpty && mockPower.writes.isEmpty) }
    }
    for (percent, left, right) in [(0, 1350.0, 1350.0), (50, 3350, 3564), (100, 5349, 5777), (25, 2350, 2457)] {
        let manual = Request(config: Config(profile: .manual, manualPercent: percent))
        let reply = try controller.apply(manual)
        precondition(reply == ControlState(forced: true))
        precondition(mockFans.values["F0Tg"] == left && mockFans.values["F1Tg"] == right)
    }
    heat = .fair
    for (percent, expected) in [(10, true), (65, false), (75, false)] {
        let response = try controller.apply(Request(config: Config(profile: .manual, manualPercent: percent)))
        precondition(response.manualBoost == expected)
    }
    heat = .nominal
    temp = 85
    let safety = try controller.apply(Request(config: Config(profile: .manual, manualPercent: 0)))
    precondition(safety.manualBoost && mockFans.values["F0Tg"] == 5349 && mockFans.values["F1Tg"] == 5777)
    let maximum = try controller.apply(Request(config: Config(profile: .manual, manualPercent: 100)))
    precondition(!maximum.manualBoost)
    temp = 80
    let cooled = try controller.apply(Request(config: Config(profile: .manual, manualPercent: 0)))
    precondition(!cooled.manualBoost && mockFans.values["F0Tg"] == 1350 && mockFans.values["F1Tg"] == 1350)
    _ = try controller.apply(Request(config: Config()))
    precondition(mockFans.values["F0md"] == 0 && mockFans.values["F1md"] == 0)
    let both = Request(config: Config(enabled: true, threshold: 80, action: .both))
    let state = try controller.apply(both)
    precondition(state.forced && state.triggered && state.limited)
    precondition(mockFans.values["F0Tg"] == 5349 && mockFans.values["F1Tg"] == 5777)
    precondition(mockPower.battery == 1 && mockPower.charger == 1)
    temp = 73
    now = 2
    _ = try controller.apply(both)
    now = 23
    let restored = try controller.apply(both)
    precondition(restored == ControlState() && mockPower.battery == 0 && mockPower.charger == 2)
    precondition(mockFans.values["F0md"] == 0 && mockFans.values["F1md"] == 0)
    temp = 90
    _ = try controller.apply(both)
    _ = try controller.apply(Request(config: both.config, pause: true))
    precondition(mockPower.charger == 2 && !controller.fans.isControlling)
    _ = try controller.apply(both)
    temp = nil
    do {
        _ = try controller.apply(both)
        preconditionFailure("Потеря графического датчика не распознана")
    } catch { try controller.reset() }
    precondition(!controller.fans.isControlling && mockPower.battery == 0)
    temp = 90
    let slow = try controller.apply(Request(config: Config(enabled: true, action: .slow), conflict: true))
    precondition(!slow.forced && slow.limited)
    _ = try controller.apply(Request(config: Config(), stop: true))
    precondition(mockPower.charger == 2)
    do {
        _ = try controller.apply(Request(config: both.config, conflict: true))
        preconditionFailure("Не замечена другая программа")
    } catch { try controller.reset() }
    precondition(mockFans.values["F0md"] == 0 && mockPower.battery == 0)
}
