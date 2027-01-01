import Foundation

func runPolicyTests() {
    var policy = ThermalPolicy()
    // «Авто» не должен записывать ничего даже на жаре, при отсутствии выбранного правила.
    for t in stride(from: 40.0, through: 110.0, by: 1) {
        let d = policy.update(Config(), peak: t, time: t, thermal: .critical)
        precondition(d == Decision())
    }
    for profile in Profile.allCases {
        var p = ThermalPolicy()
        var last: Double = -1
        for t in 35...105 {
            let d = p.update(Config(profile: profile), peak: Double(t), time: Double(t)*2)
            precondition(!d.limit && !d.triggered)
            if let value = d.fraction {
                precondition(value >= last && value >= 0 && value <= 1)
                last = value
            }
            if profile == .maximum || (profile != .auto && t >= 85) { precondition(d.fraction == 1) }
        }
    }
    for action in HeatAction.allCases {
        var p = ThermalPolicy()
        let c = Config(enabled: true, threshold: 80, action: action)
        let active = Decision(fraction: action == .slow ? nil : 1, limit: action != .cool, triggered: true)
        precondition(p.update(c, peak: 79.9, time: 0) == Decision())
        precondition(p.update(c, peak: 80, time: 2) == active)
        precondition(p.update(c, peak: 76, time: 4) == active)
        precondition(p.update(c, peak: 75, time: 6) == active)
        precondition(p.update(c, peak: 75.1, time: 24) == active)
        precondition(p.update(c, peak: 72, time: 28) == active)
        precondition(p.update(c, peak: 70, time: 46) == active)
        precondition(p.update(c, peak: 71, time: 48) == Decision())
        precondition(p.update(c, peak: 85, time: 52) == active)
        precondition(p.update(Config(), peak: 85, time: 54) == Decision())
    }
    // Ручное положение действует при обычной температуре. Приоритеты защиты
    // и гистерезис сохраняются даже во время перемещения ползунка.
    var manual = ThermalPolicy()
    var selected = Config(profile: .manual, enabled: true, threshold: 81, action: .slow, manualPercent: 20)
    precondition(selected.needsFans && selected.needsControl)
    precondition(manual.update(selected, peak: 80, time: 0) == Decision(fraction: 0.2))
    precondition(manual.update(selected, peak: 81, time: 1) == Decision(fraction: 0.2, limit: true, triggered: true))
    precondition(manual.update(selected, peak: 85, time: 2).fraction == 1)
    selected.action = .cool
    selected.manualPercent = 0
    precondition(manual.update(selected, peak: 76, time: 3) == Decision(fraction: 1, triggered: true))
    selected.manualPercent = 37
    precondition(manual.update(selected, peak: 75, time: 22).fraction == 1)
    precondition(manual.update(selected, peak: 75, time: 23) == Decision(fraction: 0.37))
    selected.enabled = false
    precondition(manual.update(selected, peak: 60, time: 24, thermal: .fair).fraction == 0.65)
    for level in [ProcessInfo.ThermalState.serious, .critical] {
        precondition(manual.update(selected, peak: 60, time: 25, thermal: level).fraction == 1)
    }
    selected.manualPercent = 90
    precondition(manual.update(selected, peak: 60, time: 26, thermal: .fair).fraction == 0.9)
    precondition(manual.update(Config(), peak: 60, time: 27) == Decision())
    let peak = SensorReading(cpu: 52, gpu: 67, fans: [], fanCount: 0).peak
    precondition(peak == 67)
    let c = Config(profile: .quiet, enabled: true, threshold: 72, action: .both)
    precondition(policy.update(c, peak: 78, time: 120).fraction == 1)
    var changed = c
    changed.threshold = 92
    precondition(!policy.update(changed, peak: 78, time: 122).limit)
    precondition(policy.update(changed, peak: 70, time: 124, thermal: .serious).fraction == 1)
    var slow = ThermalPolicy(), medium = ThermalPolicy()
    for t in 48...84 {
        let a = slow.update(Config(profile: .quiet), peak: Double(t), time: Double(t))
        let b = medium.update(Config(profile: .standard), peak: Double(t), time: Double(t))
        precondition(a.fraction! < b.fraction!)
    }
}

@main
struct Tests {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "--test-brake-parent" { try runBrakeParent(); return }
        if CommandLine.arguments.dropFirst().first == "--eset-fixture" { try testESETFixture(); return }
        runESETLoadTests()
        try runESETScanTests()
        print("Порог нагрузки ESET, повторные события, сеансы, приоритеты, пауза и возобновление - успешно")
        try runBrakeTests()
        runProcessorSamplerTests()
        try runApplicationControlTests()
        print("Приоритет, восстановление, обычное и принудительное завершение тестовых программ - успешно")
        print("Общая загрузка и список процессов - успешно")
        try runHistoryStoreTests()
        print("Запись и чтение истории - успешно")
        try runPreferencesTests()
        print("Сохранение режимов и настроек - успешно")
        runPolicyTests()
        print("Профили, порог, задержка возврата и оба датчика - успешно")
        try runCompatibilityTests()
        print("Датчики Intel и M1-M5, Mac без вентилятора, один вентилятор и питание от сети - успешно")
        try testController()
        print("Совместная работа, потеря датчиков и сон - успешно")
        try runInstallerTests()
        try runServiceTests()
        print("Подписи, доступ к службе, таймаут и установщик - успешно")
        try runPowerTests()
        print("Энергосбережение и восстановление режимов - успешно")
        try runFanTests()
        print("Вентиляторы и возврат управления - успешно")
    }
}
